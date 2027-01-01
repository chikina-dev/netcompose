import Domain
import Foundation

/// A borrow of one controller's current mutation slot. Substeps may share
/// the borrow, but it expires as soon as the enclosing operation returns.
package final class MutationPermit: Sendable {
    fileprivate init() {}
}

struct MutationSlot {
    private var active: MutationPermit?
    private var dispatched = false
    private var surveyed = false
    private var waiters = [CheckedContinuation<MutationPermit, Never>]()

    mutating func claim() -> MutationPermit? {
        guard active == nil else { return nil }
        let permit = MutationPermit()
        active = permit
        return permit
    }

    mutating func enqueue(_ waiter: CheckedContinuation<MutationPermit, Never>) {
        waiters.append(waiter)
    }

    func require(_ permit: MutationPermit) throws {
        guard active === permit else { throw Problem("Expired or foreign controller mutation") }
    }

    func current() throws -> MutationPermit {
        guard let active else { throw Problem("No controller mutation is active") }
        return active
    }

    mutating func beginRestartSurvey(_ permit: MutationPermit) throws {
        try require(permit)
        guard !surveyed, !dispatched else { throw Problem("Restart already submitted") }
        surveyed = true
    }

    mutating func dispatch(_ permit: MutationPermit) throws {
        try require(permit)
        guard !dispatched else { throw Problem("Controller plan already dispatched") }
        dispatched = true
    }

    mutating func release(_ permit: MutationPermit) {
        dispatched = false
        surveyed = false
        precondition(active === permit)
        if waiters.isEmpty {
            active = nil
        } else {
            let next = MutationPermit()
            active = next
            waiters.removeFirst().resume(returning: next)
        }
    }
}


package struct ControllerMutations: Sendable {
    let permits: [Owner: MutationPermit]

    package func permit(for controller: Controller) throws -> MutationPermit {
        guard let permit = permits[controller.owner] else {
            throw Problem("Service outside the admitted operation: \(controller.owner.service)")
        }
        return permit
    }
}


package struct StopRequest: Equatable, Sendable {
    package let record: Record
    let order: StopOrder

    fileprivate init(_ record: Record, order: StopOrder) {
        self.record = record
        self.order = order
    }
}


struct StopAuthority {
    private(set) var intent = StopIntent.none
    private var pending: StopRequest?
    private(set) var unwritten: StopRecovery?
    private(set) var blockers = StopBlockers()

    private enum Progress {
        case retiring(TransactionID)
        case confirming(TransactionID)
        case removal(SavedStops)
    }
    private var progress: Progress?

    // A second write cannot supersede a saved group until it commits.
    var predecessor: TransactionID? { intent.needsWrite ? savedGroup : nil }

    var savedGroup: TransactionID? {
        switch progress {
        case .retiring(let group), .confirming(let group): return group
        case .removal(let receipt): return receipt.group
        case nil: return nil
        }
    }

    var removal: SavedStops? {
        guard !intent.needsWrite, case .removal(let group) = progress else { return nil }
        return group
    }

    var retirement: TransactionID? {
        guard !intent.needsWrite, case .retiring(let group) = progress else { return nil }
        return group
    }
    var confirmation: TransactionID? {
        guard !intent.needsWrite, case .confirming(let group) = progress else { return nil }
        return group
    }
    var awaitingWriteResult: Bool { pending != nil }

    mutating func interrupt(_ record: Record, order: StopOrder) -> StopRequest {
        let request = StopRequest(record, order: order)
        intent.apply(.interrupt)
        pending = request
        return request
    }

    mutating func acknowledge(
        _ request: StopRequest,
        owner: ContainerID?,
        persisted: SavedStops
    ) -> Bool {
        let current =
            pending == request && owner == request.record.id && persisted.members.contains(request.record.id)
        guard intent.apply(current ? .acknowledge : .stale) else { return false }
        pending = nil
        unwritten = nil
        blockers = StopBlockers()
        // Acceptance fences this generation. Only the VM owner can advance
        // it to confirmation after checking the group's retirement order.
        progress = .retiring(persisted.group)
        return true
    }

    mutating func reject(_ request: StopRequest, attempt: UUID?, waitingFor dependents: StopBlockers) {
        guard pending == request else { return }
        // The interrupted launch still owes retirement of a late reply.
        pending = nil
        unwritten = .init(order: request.order, record: request.record, attempt: attempt)
        blockers.formUnion(dependents)
    }

    /// A failed admission may add dependencies but cannot discharge a
    /// previous one. Only a new saved group or a fresh VM survey can do so.
    mutating func retain(_ recovery: StopRecovery, waitingFor dependencies: StopBlockers) {
        pending = nil
        unwritten = recovery
        blockers.formUnion(dependencies)
        intent.apply(.saveFailed)
    }

    /// Retiring a VM during daemon shutdown cannot acknowledge a failed
    /// manual stop. Its group suppresses policy starts in the cold inventory.
    mutating func awaitRetirement(in group: TransactionID, waitingFor dependencies: StopBlockers) {
        var remaining = dependencies
        if savedGroup == group { remaining.formUnion(blockers) }
        finish()
        blockers = remaining
        progress = .retiring(group)
    }

    /// The deletion transaction owns the absence receipt. This VM retains
    /// the order for a withdrawal, without opening a second confirmation.
    mutating func transferToRemoval(_ group: SavedStops, waitingFor dependencies: StopBlockers) {
        finish()
        blockers = dependencies
        progress = .removal(group)
    }

    mutating func awaitConfirmation(in group: TransactionID) {
        finish()
        progress = .confirming(group)
    }

    mutating func finish() {
        pending = nil
        unwritten = nil
        blockers = StopBlockers()
        progress = nil
        intent.apply(.saved)
    }
}


/// Re-observe the decision inputs under one ordered set of mutation slots.
/// The observations cannot escape the read and conditional write interval.
package struct DecisionInputs: Sendable {
    private let controllers: [Controller]
    private let journal: any ProjectJournal

    package init(controllers: [Controller], journal: any ProjectJournal) {
        self.controllers = controllers
        self.journal = journal
    }

    package func reconcile(_ current: CandidateSnapshot, using writer: CandidateWriter) async throws {
        let command = try writer.decisionAuthority(for: current, controllers: controllers)
        try await Controller.withMutations(controllers) { slots in
            let id = current.request.id
            guard current.canDecide, current.request.project == journal.project,
                try journal.candidate(id) == current
            else { throw Problem("Decision inputs changed") }
            var remaining = current.status.members
            var evidence = [DecisionEvidence]()
            for member in controllers {
                guard member.owner.project == current.request.project,
                    let status = remaining.removeValue(forKey: member.owner.service)
                else { throw Problem("Foreign decision owner") }
                if let fact = try await member.decisionEvidence(
                    id,
                    status: status,
                    preserving: current.intent.members[member.owner.service]?.preserving,
                    using: slots.permit(for: member)
                ) {
                    evidence.append(fact)
                }
            }
            guard remaining.isEmpty else { throw Problem("Missing decision owner") }
            try writer.withRegistration {
                try journal.commitActivation(current, evidence: evidence, command: command)
            }
        }
    }
}
