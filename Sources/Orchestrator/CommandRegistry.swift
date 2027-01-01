import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A subscriber can name a command, cancel its wait or read its result.
/// The execution host owns the pinned stop handles and the resource claims.
struct RequestIntake {
    enum Route {
        case retry(DecisionRetry, any ClientCommand)
        case pinnedStop(Enrollment)
        case individual(Enrollment)
        case shared(SharingKey, Enrollment)
    }

    enum Reply {
        case single(AsyncStream<UUID>.Continuation?)
        case foreground
    }

    let reply: Reply
    let request: any CommandInput
    var registrations: AsyncStream<UUID>.Continuation? {
        if case .single(let registrations) = reply { return registrations }
        return nil
    }

    let command: CommandPreparation?

    init(_ request: any CommandInput, reply: Reply) {
        self.request = request
        self.reply = reply
        command = request.command.mutation.map { CommandPreparation(request, action: $0) }
    }
}

/// Selection and installation share one actor turn. The selector has no
/// access to the ledger's resource grants or recovery locks.
struct Enrollment {
    let command: CommandPreparation?
    let ticket: ProjectTicket?
    let instant: ContinuousClock.Instant

    fileprivate init(_ input: RequestIntake, _ ticket: ProjectTicket?, at instant: ContinuousClock.Instant) {
        command = input.command
        self.ticket = ticket
        self.instant = instant
    }
}


/// A separate value for a pending withdrawal prevents the caller from
/// discarding the required settlement between selection and registration.
struct CommandPlan {
    fileprivate let selection: RequestSelection
    fileprivate let withdrawal: RemoteAbort?
    var needsWithdrawal: Bool { withdrawal != nil }

    func freeze(observed: Set<String>) throws -> OperationRequest {
        try selection.freeze(observed: observed)
    }
}

struct RegisteredChange {
    let selection: RequestSelection
    let withdrawal: DecisionRegistration?

    fileprivate init(_ plan: CommandPlan, withdrawal: DecisionRegistration?) {
        self.selection = plan.selection
        self.withdrawal = withdrawal
    }
}


/// The receiver selects a declaration without receiving a daemon, workspace
/// or execution permit. Only the project queue can deliver it to the owners.
enum RegistrationIntent: Sendable {
    case stop
    case compose(ProjectSpec, selected: [String], build: Bool, foreground: Bool)
    case down([String])
    case services(Action, [String: Spec]?, [String], ProjectAdmission.Source)
}


/// All lookups are bound at composition. In particular, a read-only
/// protocol existential must not be a downcastable reference to the store.
struct CommandRegistry: Sendable {
    private let select: @Sendable (any CommandInput) throws -> ProjectTicket?
    private let decisions: DecisionIntake
    private let clock: any LifecycleClock

    init(lookup: any ProjectLookup, decisions: DecisionIntake, clock: any LifecycleClock) {
        self.clock = clock
        select = { try ProjectTicket($0, in: lookup) }
        self.decisions = decisions
    }

    func register(
        _ intake: RequestIntake,
        restartInFlight: @autoclosure () -> Bool,
        canPinStop: Bool
    ) throws -> RequestIntake.Route {
        let request = intake.request
        let now = clock.now
        if let command = request as? any ClientCommand, let retry = try decisions.retry(for: command) {
            return .retry(retry, command)
        }
        // Settlement of an earlier request did not create a new stream.
        // A fresh foreground publication needs a caller that takes its logs.
        switch (request.command.kind, intake.reply) {
        case (.foregroundUp, .foreground): break
        case (.foregroundUp, .single), (_, .foreground): throw Problem("Missing foreground attachment")
        default: break
        }

        if intake.command?.action == .restart, restartInFlight() {
            throw Problem("Conflicting project operation: restart")
        }

        let ticket: ProjectTicket?
        do { ticket = try select(request) } catch {
            guard intake.command?.action == .stop, canPinStop else { throw error }
            return .pinnedStop(Enrollment(intake, nil, at: now))
        }

        let enrollment = Enrollment(intake, ticket, at: now)
        if let key = SharingKey(request, ticket: ticket) { return .shared(key, enrollment) }
        return .individual(enrollment)
    }

    static func declaration(for request: OperationRequest) throws -> RegistrationIntent {
        guard request.command.mutation == request.action else { throw Problem("Operation changed") }
        if request.action == .stop { return .stop }
        switch request.command {
        case .up(let definition, let selected, let build),
            .foregroundUp(let definition, let selected, let build):
            guard request.project == definition.name else { throw Problem("Inconsistent project identifier") }
            return .compose(
                definition,
                selected: selected,
                build: build,
                foreground: request.command.kind == .foregroundUp
            )
        case .down(let selected, _):
            return .down(selected)
        case .project(let action, let specs, let selected):
            return .services(action, specs, selected, .compose())
        case .lifecycle(let action, let spec):
            return .services(action, spec.map { [request.service: $0] }, [request.service], .standalone)
        default:
            throw Problem("Missing project declaration")
        }
    }

    func plan(_ selection: RequestSelection) throws -> CommandPlan {
        try selection.recheck()
        return try CommandPlan(selection: selection, withdrawal: decisions.withdrawal(for: selection.input))
    }

    func interruption(
        _ plan: CommandPlan,
        for required: [Resource],
        active: [Resource: Action]
    ) throws -> OperationRequest? {
        try plan.selection.recheck(required)
        let request = plan.selection.input
        var shouldInterrupt = false
        for (claim, action) in active where required.contains(where: { $0.conflicts(with: claim) }) {
            switch (action, request.command.mutation) {
            case (.restart, .restart), (.up, .down):
                throw Problem("Conflicting project operation: \(action)")
            case (.restart, .stop), (.start, .stop), (.up, .stop):
                if claim.project == request.project { shouldInterrupt = true }
            default: break
            }
        }
        guard shouldInterrupt else { return nil }
        return try plan.selection.interruption()
    }

    func register(_ plan: CommandPlan, withdrawal: WithdrawalIntake? = nil) throws -> RegisteredChange {
        switch (plan.withdrawal, withdrawal) {
        case (nil, nil):
            return RegisteredChange(plan, withdrawal: nil)
        case (let owner?, let intake?) where intake.belongs(to: plan.selection):
            let receipt = try intake.accept(owner, through: decisions)
            return RegisteredChange(plan, withdrawal: receipt)
        default:
            throw Problem("Withdrawal does not match command registration")
        }
    }

    func register(
        _ retry: DecisionRetry,
        command: any ClientCommand,
        notifying observer: AsyncStream<UUID>.Continuation?
    ) throws -> DecisionRegistration {
        try decisions.accept(retry, from: command, notifying: observer)
    }
}
