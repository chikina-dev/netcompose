import Domain
import Foundation
import NetworkAPI
import Synchronization

/// The attempt's admission window can expire independently of the
/// durable exit. It cannot extend the old permit or consume that exit.
package struct ExpiredLaunchWindow: Error, CustomStringConvertible {
    package init() {}
    package var description: String { "Launch expired before delivery" }
}

struct ExpiredRetryAdmission: Error, Sendable {
    let ticket: RestartTicket
}

extension LaunchInput {
    /// An absent source must clear readiness even if it was the last one.
    func observing(_ sources: [String: DependencySource]) -> Self {
        var current = self
        let visible = sources.compactMapValues { $0.available(in: transaction) }
        current.dependencies = dependencies.observing(visible)
        return current
    }
}


/// Persistence receives the original launch facts, never a caller-selected
/// list of checks. The result is recomputed against rows in its write transaction.
package struct LaunchClaim: Sendable {
    fileprivate let input: LaunchInput
    private let sources: [String: DependencySource]
    private let clock: any LifecycleClock
    private let daemon: UUID
    private let operation: UUID?
    private let registration: CandidateWriter?
    package let attempt: UUID

    package var record: Record { input.record }
    package var priorHistory: RestartHistory { input.history }
    package var priorDemand: RestartIntent? { input.demand }
    package var allocation: Lease { input.lease }
    package var owner: Owner { input.owner }
    package var project: ProjectID { input.membership.id }
    package var reason: (kind: String, source: String) {
        switch input.reason {
        case .start(let id), .up(let id): ("activation", id.description)
        case .requested(let id): ("restart", id.description)
        case .policy: ("policy", daemon.uuidString)
        case .retry(let ticket): ("retry", ticket.exit.uuidString)
        case .replacement(let attempt): ("replacement", attempt.uuidString)
        }
    }
    var membership: ProjectMembership { input.membership }

    fileprivate func afterNonDelivery(_ failure: Error) -> Error {
        if failure is ExpiredLaunchWindow, case .retry(let ticket) = input.reason {
            return ExpiredRetryAdmission(ticket: ticket)
        }
        return failure
    }
    package var transaction: TransactionID? {
        switch input.reason {
        case .retry, .replacement: nil
        case .start, .up, .requested, .policy: input.transaction
        }
    }

    fileprivate init(
        input: LaunchInput,
        sources: [String: DependencySource],
        daemon: UUID,
        operation: UUID?,
        registration: CandidateWriter?,
        attempt: UUID,
        clock: any LifecycleClock
    ) {
        self.input = input
        self.sources = sources
        self.daemon = daemon
        self.operation = operation
        self.registration = registration
        self.attempt = attempt
        self.clock = clock
    }

    /// The delivery table groups up and start as activation. Compare the
    /// admitted action before that projection can erase the difference.
    package func validateCandidate(_ intent: ProjectIntent?) throws {
        guard let intent else {
            guard registration?.hasAssignment != true, operation == nil else {
                throw Problem("Missing admitted launch intent")
            }
            return
        }

        guard let transaction, operation == intent.operation,
            let registration, registration.belongs(to: intent),
            registration.key == .container(transaction, CandidateMember(owner.service, record.id))
        else {
            throw Problem("Launch command changed")
        }
        let action: Action
        switch input.reason {
        case .up: action = .up
        case .start, .policy: action = .start
        case .requested(let request):
            // A restored restart uses a new start transaction and the original reason.
            action = request == transaction ? .restart : .start
        case .retry, .replacement: throw Problem("Independent launch in candidate")
        }
        guard intent.action == action else { throw Problem("Launch action changed") }
    }

    func withRegistration<T>(_ body: () throws -> T) throws -> T {
        if let registration { return try registration.withRegistration(body) }
        return try body()
    }

    package enum Write {
        case activate(TransactionID)
        case replace(TransactionID, RestartHistory)
        case history(RestartHistory)
    }

    /// Reobserve before the first proposal, the SQLite reservation, and
    /// delivery. The rule receives a value snapshot and no live handles.
    private func requireReady(_ current: LaunchInput, at instant: ContinuousClock.Instant? = nil) throws {
        let observed = current.observing(sources)
        let assessment = LaunchAssessment(observed, at: instant ?? clock.now)
        if case .retry(let ticket) = current.reason,
            assessment.blocked == [.deadline], assessment.waiting.isEmpty
        {
            throw ExpiredRetryAdmission(ticket: ticket)
        }
        if let wait = assessment.deferred {
            switch wait.reason {
            case .requested where !wait.missing.isEmpty, .retry where wait.triggers[.deadline] != nil:
                throw wait
            default: break
            }
        }
        try assessment.requireReady()
    }

    package func validateTime(at instant: ContinuousClock.Instant) throws {
        try requireReady(input, at: instant)
    }

    package func checkDelivery(in membership: ProjectMembership) throws {
        var current = input
        current.membership = membership
        try requireReady(current)
    }

    package func checkReservation(
        in membership: ProjectMembership,
        activation: UUID?,
        generation: UUID?,
        history: RestartHistory?,
        demand: RestartIntent?
    ) throws {
        let expected = try resolve(membership: membership, history: input.history, demand: input.demand)
        switch expected {
        case .activate:
            guard activation == attempt else { throw Problem("Activation superseded") }
        case .replace(_, let next):
            guard generation == attempt, history == next, demand == .dispatched(attempt) else {
                throw Problem("Replacement superseded")
            }
        case .history(let next):
            guard generation == attempt, history == next, demand == nil else {
                throw Problem("Retry or restoration superseded")
            }
        }
    }

    package func resolve(
        membership: ProjectMembership,
        history: RestartHistory,
        demand: RestartIntent?
    ) throws -> Write {
        var current = input
        current.membership = membership
        current.history = history
        current.demand = demand
        try requireReady(current)
        switch input.reason {
        case .start(let id), .up(let id):
            return .activate(id)
        case .requested(let request):
            guard history == input.history else { throw Problem("Replacement history changed") }
            return .replace(request, RestartHistory().resuming(attempt: attempt))
        case .policy:
            guard history == input.history else { throw Problem("Policy history changed") }
            return .history(history.resuming(attempt: attempt))
        case .retry(let ticket):
            guard history == input.history, demand == nil else { throw Problem("Retry history changed") }
            var next = history
            try next.dispatch(attempt, after: ticket.exit)
            return .history(next)
        case .replacement(let previous):
            guard history == input.history, demand == .dispatched(previous) else {
                throw Problem("Replacement history changed")
            }
            var next = history
            try next.replaceDispatch(previous, with: attempt)
            return .history(next)
        }
    }
}

/// This witness follows the noncopyable reservation into VMDispatch.
/// Abandonment before handoff must also cover errors enrolling a guest.
final class LaunchDelivery: Sendable {
    private let claim: LaunchClaim
    private let scope: LaunchScope
    private let command: (any CommandAuthority)?
    private let store: any LaunchStore

    struct Restored {
        let attempt: UUID
        let input: LaunchInput

        fileprivate init(_ claim: LaunchClaim) {
            attempt = claim.attempt
            input = claim.input
        }
    }

    private enum Resolution {
        case pending, started
        case unsent(NonDelivery)
        case unconfirmed
    }
    private let resolution = Mutex(Resolution.pending)

    fileprivate init(
        _ claim: LaunchClaim,
        in scope: LaunchScope,
        command: (any CommandAuthority)?,
        store: any LaunchStore
    ) {
        self.claim = claim
        self.scope = scope
        self.command = command
        self.store = store
    }

    func begin(_ binding: NetworkBinding) throws {
        try resolution.withLock { state in
            guard case .pending = state, binding.id == claim.attempt, binding.lease == claim.allocation
            else { throw Problem("Stale VM delivery") }
            do {
                try scope.beginDelivery(claim, command: command, store: store)
                state = .started
            } catch {
                // Return a proven non-send before the owner evaluates the
                // error. A lost reply to a committed send cannot undo it.
                try close(&state)
                throw claim.afterNonDelivery(error)
            }
        }
    }

    private func close(_ state: inout Resolution) throws {
        state = .unconfirmed
        state = .unsent(try store.closeUndelivered(claim))
    }

    /// Only the transaction that restored the original reason may return it.
    /// A superseded reservation records non-delivery without restoring history.
    @discardableResult
    func closeIfUnsent() -> Restored? {
        resolution.withLock { state in
            if case .pending = state { try? close(&state) }
            guard case .unsent(.historyRestored) = state else { return nil }
            return Restored(claim)
        }
    }

    deinit { closeIfUnsent() }
}


/// Only a successful durable claim produces the one-shot input to VMDispatch.
struct LaunchReservation: ~Copyable, Sendable {
    let generation: VMGeneration
    let admission: LaunchAdmission
    let history: RestartHistory?
    let delivery: LaunchDelivery

    fileprivate init(
        _ claim: LaunchClaim,
        admission: LaunchAdmission,
        history: RestartHistory?,
        delivery: LaunchDelivery
    ) {
        generation = VMGeneration(container: claim.record.id, attempt: claim.attempt)
        self.admission = admission
        self.history = history
        self.delivery = delivery
    }
}

extension LaunchScope {
    func reserve(
        _ input: LaunchInput,
        sources: [String: DependencySource] = [:],
        registration: CandidateWriter? = nil,
        attempt: UUID,
        clock: any LifecycleClock,
        command: (any CommandAuthority)?,
        store: any LaunchStore
    ) throws -> LaunchReservation {
        let claim = LaunchClaim(
            input: input,
            sources: sources,
            daemon: generation,
            operation: command?.submission?.id,
            registration: registration,
            attempt: attempt,
            clock: clock
        )
        try claim.checkDelivery(in: input.membership)
        var history: RestartHistory?
        let admission = try admit(
            input.record,
            for: input.owner,
            in: input.membership,
            creating: input.transaction,
            command: command
        ) {
            try requireAbsent(input.record.id)
            history = try claim.withRegistration { try store.reserveLaunch(claim) }
        }
        let delivery = LaunchDelivery(claim, in: self, command: command, store: store)
        return LaunchReservation(claim, admission: admission, history: history, delivery: delivery)
    }
}
