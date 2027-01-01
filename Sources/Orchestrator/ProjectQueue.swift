import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import Session

/// A selection can be checked again while waiting for the same resources.
/// The execution fence and changes to admission state stay with the ticket.
struct RequestSelection: Sendable {
    let input: any CommandInput
    private let scope: OperationScope
    private let verify: @Sendable ([Resource]) throws -> Void
    private let stop: @Sendable () throws -> OperationRequest
    private let freezeRequest: @Sendable (Set<String>) throws -> OperationRequest

    fileprivate init(_ ticket: RequestTicket, store: any ProjectLookup, clock: any LifecycleClock) {
        input = ticket.input
        scope = ticket.operation
        verify = { [scope] resources in
            try scope.recheck(in: store, resources: resources, at: clock.now)
        }
        freezeRequest = { [scope, input] observed in
            guard let action = input.command.mutation,
                scope.command == CommandPreparation(input, action: action)
            else { throw Problem("Mismatched command reservation") }
            return try OperationRequest(
                input: input,
                operation: scope,
                action: action,
                observed: observed,
                now: clock.now,
                wallNow: clock.wallNow
            )
        }
        stop = { [scope, input] in
            guard input.command.mutation == .stop else { throw Problem("Expected a stop selection") }
            return try OperationRequest(
                input: input,
                operation: scope,
                action: .stop,
                observed: [],
                now: clock.now,
                wallNow: clock.wallNow
            )
        }
    }

    func freeze(observed: Set<String>) throws -> OperationRequest { try freezeRequest(observed) }
    func matches(_ operation: OperationScope) -> Bool { scope === operation }
    func recheck(_ resources: [Resource] = []) throws { try verify(resources) }
    func interruption() throws -> OperationRequest { try stop() }
}


/// A ticket is captured before any asynchronous preparation. The reader
/// holds no VM handle and is not the owner of the admission claim.
struct RequestTicket: Sendable {
    let input: any CommandInput
    let operation: OperationScope
    var interruption: (request: OperationRequest, receipt: StopInterruption)?
    let fence = CancellationFence()
    var id: UUID { operation.id.value }

    func selection(in store: any ProjectLookup, clock: any LifecycleClock) -> RequestSelection {
        RequestSelection(self, store: store, clock: clock)
    }

    func read(_ subscription: OperationInbox.Subscription) async -> Output {
        let reader = Task { await subscription.read() }
        return await withTaskCancellationHandler {
            await reader.value
        } onCancel: {
            if operation.command?.action != .stop {
                operation.revoke()
                fence.revoke()
            }
        }
    }
}

struct ProjectSubmission: Sendable {
    let ticket: RequestTicket
    let spec: OperationRequest
    let declaration: RegistrationIntent
    let permit: CommandPermit
    let grant: Admission.Grant
    var resources: [Resource] { grant.resources }
    var operation: OperationScope { ticket.operation }

    init(
        _ reservation: Admission.Reservation,
        observed: Set<String>,
        plan: CommandPlan,
        store: any ProjectLookup,
        clock: any LifecycleClock
    ) throws {
        let ticket = reservation.ticket
        let permit = try ticket.operation.admit(
            in: store,
            resources: reservation.grant.resources,
            clock: clock
        )
        let interrupted = reservation.interruption
        let request =
            try interrupted?.request
            ?? plan.freeze(observed: observed)
        guard request.id == ticket.id, request.project == ticket.input.project,
            request.action == ticket.input.command.mutation
        else { throw Problem("Foreign command selection") }
        self.ticket = ticket
        spec = request
        declaration = try CommandRegistry.declaration(for: request)
        grant = reservation.grant
        self.permit = try permit.binding(
            request,
            interruptedStop: interrupted?.receipt,
            waits: reservation.waits
        )
    }
}

/// A registered operation and its durable participants cross the intake
/// boundary together. The only exception is a pinned stop on storage loss.
struct AcceptedProject: Sendable {
    let submission: ProjectSubmission
    let registration: ProjectRegistration

    init(_ submission: ProjectSubmission, _ registration: ProjectRegistration) throws {
        if !submission.operation.boundToTargets {
            guard submission.spec.action == .stop || submission.spec.action == .down,
                case .stop = registration.selection
            else { throw Problem("Missing admission receipt") }
        }
        self.submission = submission
        self.registration = registration
    }
}

struct ProjectRegistration: Sendable {
    enum Owner: Sendable {
        case change(Workspace, Workspace.Registration)
        case stop(StopPlan, unavailable: Bool, StopReconciliation?)
    }
    let owner: Owner
    var images: ProjectImages?
    var imageRemoval: ImageCompletion?

    var selection: AdmittedSelection {
        switch owner {
        case .change(_, let registration): registration.selection
        case .stop(_, _, let admission): admission.map(AdmittedSelection.stop) ?? .unchanged([])
        }
    }

    func enqueue(
        on queue: ResourceQueue,
        ticket: RequestTicket,
        exclusions: any ExclusionOwner,
        signal: ResourceNotice
    ) async throws -> ProjectObservation {
        let input: ProjectSettlement.Input
        switch selection {
        case .unchanged(let states):
            guard case .change = owner else { return .immediate(states) }
            input = .unchanged(states)
        case .project(let project):
            let result = try await project.enqueue(images: images, cancellation: ticket.fence)
            input = .candidate(project, result)
        case .services(let services):
            return .services(try await services.enqueue(cancellation: ticket.fence, notice: signal))
        case .stop(let stop):
            return .stops(try await stop.enqueue(on: queue, notice: signal))
        }
        guard case .change(let workspace, let change) = owner else { throw Problem("Missing project owner") }
        let settlement = ProjectSettlement(
            id: ticket.id,
            workspace: workspace,
            change: change,
            input: input,
            queue: queue,
            images: images,
            removal: imageRemoval,
            exclusions: exclusions
        )
        return .resource(
            try await queue.submit(settlement, as: .projectSettlement(ticket.id), notice: signal)
        )
    }
}

enum ProjectObservation: Sendable {
    case services(ServiceReceipts)
    case stops(StopReceipts)
    case immediate([ContainerStatus])
    case resource(ResourceResult<ProjectReceipt>)

    func read() async -> Result<ProjectReceipt, Error>? {
        switch self {
        case .immediate(let states): .success(ProjectReceipt(states: states))
        case .services(let group): await group.read()?.map { ProjectReceipt(states: $0) }
        case .stops(let group): await group.read()?.map { ProjectReceipt(states: $0) }
        case .resource(let result): await result.observation()
        }
    }
}

struct RegisteredProject: Sendable {
    enum Expected: Sendable {
        case changes(TargetSet<UUID>)
        case stop(TargetSet<UUID?>, unresolved: [String], unavailable: Bool)
    }

    let submission: ProjectSubmission
    let observation: ProjectObservation
    let expected: Expected
    let withdrawals: Set<String>

    /// A withdrawing reservation has no assigned VM owner. Wait only for
    /// its producer to relinquish the claim. The journal proves the outcome.
    func read() async -> Result<ProjectReceipt, Error>? {
        guard let receipt = await observation.read() else { return nil }
        do {
            for name in withdrawals { try await submission.permit.waits.wait(for: name) }
            return receipt
        } catch { return .failure(error) }
    }

    init(submission: ProjectSubmission, registration: ProjectRegistration, observation: ProjectObservation) {
        self.submission = submission
        self.observation = observation
        switch registration.owner {
        case .change(_, let change):
            withdrawals = []
            expected = .changes(change.targets)
        case .stop(let plan, let unavailable, _):
            withdrawals = plan.withdrawals
            let identities = plan.targets.map { _, target -> UUID? in
                guard case .stop(let member) = target else { return nil }
                return member.identity
            }
            expected = .stop(identities, unresolved: plan.unresolved, unavailable: unavailable)
        }
    }
}


struct QueryRequest: Sendable {
    let ticket: RequestTicket
    let reply: CheckedContinuation<Output, Never>
}

/// A resubmission owns a reply to the original request. It cannot
/// register a new change for the incoming command.
struct DecisionResumption: Sendable {
    let receipt: DecisionRegistration
    let original: OperationRequest?
    let command: any ClientCommand
    let reply: CheckedContinuation<Output, Never>
}


/// A wakeup is only an ID. A decision and its observation may race the
/// installation of a reader, so registration also enqueues a fresh read.
struct ProjectQueue {
    private enum Entry {
        case queued(RequestTicket)
        case preparing(RequestTicket)
        case withdrawing(ProjectSubmission, DecisionRegistration)
        case resolving(ProjectSubmission, DecisionRetry)
        case ready(ProjectSubmission)
        case admitting(RequestTicket)
        case accepted(AcceptedProject)
        case delivering(RequestTicket)
        case watching(RegisteredProject)
        case concluding
    }

    private var entries = [UUID: Entry]()
    private var reading = Set<UUID>()
    private var pending = Set<UUID>()
    private let events = AsyncStream<UUID>.makeStream()
    private var decisions = [UUID: DecisionResumption]()
    private var queries = [UUID: QueryRequest]()

    var notices: AsyncStream<UUID> { events.stream }

    enum Delivery {
        case query(QueryRequest)
        case prepare(RequestTicket)
        case withdraw(ProjectSubmission, DecisionRegistration)
        case register(ProjectSubmission)
        case execute(AcceptedProject)
        case observe(RegisteredProject)
        case resume(DecisionResumption)
    }

    var queued: Set<UUID> { Set(entries.keys) }

    var pendingDeliveries: Set<UUID> {
        queued.union(queries.keys).union(decisions.keys)
    }
    func owns(_ id: UUID) -> Bool { entries[id] != nil }
    func notice(_ id: UUID) -> ResourceNotice { ResourceNotice(id, events: events.continuation) }

    /// The daemon owns the queue and the inbox in one actor turn. Subscribe
    /// only after the stream accepted the ticket and before yielding the turn.
    mutating func submit(
        _ ticket: RequestTicket,
        inbox: inout OperationInbox,
        journal: any OperationReader
    ) -> OperationInbox.Subscription? {
        guard ticket.input.command.mutation != nil, entries[ticket.id] == nil, decisions[ticket.id] == nil,
            case .enqueued = events.continuation.yield(ticket.id)
        else { return nil }
        entries[ticket.id] = .queued(ticket)
        return inbox.subscribe(ticket.id, journal: journal)
    }

    mutating func submit(_ query: QueryRequest) -> Bool {
        let id = query.ticket.id
        guard query.ticket.input.command.mutation == nil, queries[id] == nil,
            case .enqueued = events.continuation.yield(id)
        else { return false }
        queries[id] = query
        return true
    }

    mutating func submit(_ retry: DecisionResumption) -> Bool {
        let id = retry.receipt.key.operation
        guard entries[id] == nil, decisions[id] == nil,
            case .enqueued = events.continuation.yield(id)
        else { return false }
        decisions[id] = retry
        return true
    }

    mutating func stage(_ proposal: ProjectSubmission, registration: RegisteredChange) throws {
        let id = proposal.ticket.id
        guard case .preparing(let ticket) = entries[id], ticket.operation === proposal.operation,
            proposal.spec.id == id, registration.selection.matches(ticket.operation)
        else { throw Problem("Project is no longer preparing") }
        if let withdrawal = registration.withdrawal {
            guard withdrawal.key.operation == id, withdrawal.key.project == proposal.spec.project,
                proposal.spec.action == .down
            else { throw Problem("Wrong withdrawal owner") }
            entries[id] = .withdrawing(proposal, withdrawal)
        } else {
            entries[id] = .ready(proposal)
        }
        events.continuation.yield(id)
    }

    mutating func resume(_ receipt: WithdrawalConfirmation) throws {
        let id = receipt.key.operation
        guard case .resolving(let proposal, let expected) = entries[id], expected == receipt.key
        else { throw Problem("Withdrawal does not belong to a waiting command") }
        try proposal.permit.confirmWithdrawal(receipt)
        entries[id] = .ready(proposal)
        events.continuation.yield(id)
    }

    mutating func accept(_ project: AcceptedProject) throws {
        let id = project.submission.spec.id
        guard case .admitting(let ticket) = entries[id], ticket.operation === project.submission.operation
        else { throw Problem("Stale project registration") }
        entries[id] = .accepted(project)
        events.continuation.yield(id)
    }

    mutating func watch(_ project: RegisteredProject) throws {
        let id = project.submission.spec.id
        guard case .delivering(let ticket) = entries[id], ticket.operation === project.submission.operation
        else { throw Problem("Stale project observation") }
        entries[id] = .watching(project)
        events.continuation.yield(id)
    }

    /// A notification carries no authority. Atomically take the next
    /// delivery from its owner before letting the host suspend.
    mutating func take(_ id: UUID) -> Delivery? {
        if let query = queries.removeValue(forKey: id) { return .query(query) }
        if let retry = decisions.removeValue(forKey: id) { return .resume(retry) }
        switch entries[id] {
        case .queued(let ticket):
            entries[id] = .preparing(ticket)
            return .prepare(ticket)
        case .withdrawing(let proposal, let receipt):
            entries[id] = .resolving(proposal, receipt.key)
            return .withdraw(proposal, receipt)
        case .ready(let proposal):
            entries[id] = .admitting(proposal.ticket)
            return .register(proposal)
        case .accepted(let project):
            entries[id] = .delivering(project.submission.ticket)
            return .execute(project)
        case .watching(let project):
            guard reading.insert(id).inserted else {
                pending.insert(id)
                return nil
            }
            return .observe(project)
        case .preparing, .resolving, .admitting, .delivering, .concluding, nil: return nil
        }
    }

    mutating func finishRead(_ id: UUID) {
        reading.remove(id)
        if pending.remove(id) != nil, case .watching = entries[id] {
            events.continuation.yield(id)
        }
    }

    mutating func conclude(_ id: UUID) -> Bool {
        guard case .watching = entries[id] else { return false }
        entries[id] = .concluding
        return true
    }

    mutating func finish(_ id: UUID) { entries[id] = nil }

    func cancel(_ id: OperationID) {
        switch entries[id.value] {
        case .queued(let ticket), .preparing(let ticket), .admitting(let ticket), .delivering(let ticket):
            ticket.fence.revoke()
        case .withdrawing(let proposal, _), .resolving(let proposal, _), .ready(let proposal):
            proposal.ticket.fence.revoke()
        case .accepted(let project): project.submission.ticket.fence.revoke()
        case .watching(let project): project.submission.ticket.fence.revoke()
        case .concluding, nil: break
        }
    }

    func cancelLaunches() {
        for (id, entry) in entries {
            let action: Action?
            switch entry {
            case .queued(let ticket), .preparing(let ticket), .admitting(let ticket), .delivering(let ticket):
                action = ticket.operation.command?.action
            case .withdrawing(let proposal, _), .resolving(let proposal, _), .ready(let proposal):
                action = proposal.spec.action
            case .accepted(let project): action = project.submission.spec.action
            case .watching(let project): action = project.submission.spec.action
            case .concluding: continue
            }
            if action == .up || action == .start || action == .restart { cancel(OperationID(id)) }
        }
    }

    mutating func close() { events.continuation.finish() }
}
