import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI

package struct DeliveredNotice: Sendable {
    package let receipt: PendingAcknowledgement
    fileprivate init(_ receipt: PendingAcknowledgement) { self.receipt = receipt }
}

/// The home lock or the live VM slot must establish absence before
/// registering this owner. A pending release owns its own retry budget.
private struct AttachmentReconciliation: ResourceReconciliation {
    let allocation: NetworkCoordinator
    let binding: NetworkBinding
    let owner: Owner
    let record: Record?
    let storage: any NetworkStore
    let epoch: NetworkEpoch
    var detached: Bool?

    func nextProposal() -> UUID? { detached == nil ? binding.id : nil }

    mutating func apply(_ id: UUID) async throws {
        guard id == binding.id, detached == nil else { throw OwnershipConflict(owner: owner) }
        detached = try await allocation.retireAttachment(
            binding,
            for: owner,
            record: record,
            storage: storage,
            epoch: epoch
        )
    }

    func resolve() throws -> Bool {
        guard let detached else { throw OwnershipConflict(owner: owner) }
        return detached
    }
}


/// Only this coordinator can bind a transfer to a launch window.
struct AllocationTransfer: Sendable {
    fileprivate init(
        _ release: NetworkRelease,
        for target: ContainerID,
        revision: UInt64,
        window: AllocationWindow
    ) {
        self.revision = revision
        self.release = release
        self.target = target
        self.window = window
    }

    let release: NetworkRelease
    let revision: UInt64
    let target: ContainerID
    let window: AllocationWindow
}

/// A saved transfer cannot be delivered with a replacement clock or lease.
struct TransferReservation: ~Copyable, Sendable {
    fileprivate let coordinator: NetworkCoordinator
    fileprivate let lease: Lease
    fileprivate let binding: NetworkBinding?
    fileprivate let authority: AllocationTransfer
    fileprivate let storage: any NetworkStore

    consuming func deliver() async throws -> Lease? {
        guard let change = authority.release.transfer else { throw OwnershipConflict(owner: lease.owner) }
        let delivery = AllocationDelivery(authority, owner: lease.owner)
        let store = storage
        try authority.window.authorized(for: lease.owner) {
            try store.beginAllocationDelivery(delivery)
        }
        return try await coordinator.transition(lease, after: binding, transfer: change)
    }
}


/// The owner retains the original lease until the daemon confirms retirement.
package struct PrepareReservation: Sendable {
    package let request: NetworkChange
    package let instance: InstanceID
    package let writer: CandidateWriter?

    fileprivate init(request: NetworkChange, instance: InstanceID, writer: CandidateWriter?) {
        self.request = request
        self.instance = instance
        self.writer = writer
    }
}

/// Cold review is scoped to the actual VM registry at daemon composition.
/// A caller can supply only an observation, not a substitute VM slot.
package struct AttachmentRecovery: Sendable {
    private let launches: LaunchScope
    private let coordinator: NetworkCoordinator

    package init(runtime: any RuntimeFactory, launches: LaunchScope) {
        self.launches = launches
        coordinator = NetworkCoordinator(runtime: runtime)
    }

    package func reconcile(
        _ binding: NetworkBinding,
        in file: any ManagedStorage,
        epoch: NetworkEpoch
    ) async throws {
        let owner = Owner(project: file.project, service: file.service)
        guard binding.lease.owner == owner, let record = try file.inspect().record else {
            throw OwnershipConflict(owner: owner)
        }
        try await launches.whileAbsent(record.id) {
            _ = try await coordinator.reconcileAttachment(
                binding,
                for: owner,
                record: record,
                storage: file,
                epoch: epoch,
                on: launches.resources
            )
        }
    }
}

package struct NetworkCoordinator: Sendable {
    private let access: any NetworkAccess
    init(runtime: any NetworkAccess) { access = runtime }
    var lease: Lease?
    var binding: NetworkBinding?
    var cleanup = Cleanup.clear
    // A session handoff fences old requests. It says nothing about which
    // allocations still exist for this particular container.
    var unobserved: ContainerID?

    @CaseKind
    enum Cleanup: Equatable, Sendable {
        case clear
        case unconfirmed
        case tracked(NetworkRelease)

        var record: NetworkRelease? {
            if case .tracked(let pending) = self { return pending }
            return nil
        }
    }

    @discardableResult
    mutating func reserveReturn(
        _ request: ReturnReservation,
        in storage: any NetworkStore
    ) throws -> NetworkRelease {
        guard cleanup.record == request.expected else { throw Problem("Superseded return") }
        let next = try storage.reserveReturn(request)
        cleanup = .tracked(next)
        return next
    }


    package static func verifyOwner(
        _ lease: Lease,
        record: Record,
        storage: any NetworkStore,
        in state: NetworkSnapshot
    ) throws {
        let owner = Owner(project: storage.project, service: record.service)
        guard lease.owner == owner, lease.instance == state.instance,
            state.leases[owner] == lease, record.boot.spec.networks == lease.requests,
            let current = state.registrations[owner], current.accepts(lease),
            case .container(let project, record.id) = current.identity,
            try storage.owns(record, projectID: project)
        else { throw OwnershipConflict(owner: owner) }
    }

    private static func verifyRetiringBinding(
        _ binding: NetworkBinding,
        record: Record,
        storage: any NetworkStore,
        in state: NetworkSnapshot
    ) throws {
        let owner = binding.lease.owner
        guard let current = state.leases[owner], state.bindings[owner] == binding else {
            throw OwnershipConflict(owner: owner)
        }
        try verifyOwner(current, record: record, storage: storage, in: state)
        if binding.lease != current {
            let pending = try storage.pendingNetworkRelease(record.id)
            guard pending?.provesRetirement(of: binding, on: current) == true else {
                throw OwnershipConflict(owner: owner)
            }
        }
    }

    /// The caller establishes VM absence under the controller slot or
    /// exclusive cold inventory. Only the allocation owner may detach the
    /// binding, after checking its current session and any transfer receipt.
    @discardableResult
    func reconcileAttachment(
        _ observed: NetworkBinding,
        for owner: Owner,
        record: Record?,
        storage: any NetworkStore,
        epoch: NetworkEpoch,
        on queue: ResourceQueue
    ) async throws -> Bool {
        let review = AttachmentReconciliation(
            allocation: self,
            binding: observed,
            owner: owner,
            record: record,
            storage: storage,
            epoch: epoch
        )
        return try await review.converge(on: queue, as: .attachment(owner, observed.id))
    }

    fileprivate func retireAttachment(
        _ observed: NetworkBinding,
        for owner: Owner,
        record: Record?,
        storage: any NetworkStore,
        epoch: NetworkEpoch
    ) async throws -> Bool {
        guard observed.lease.owner == owner, owner.project == storage.project else {
            throw OwnershipConflict(owner: owner)
        }
        let current = try await networks.perform(.inspect)
        try epoch.verify(current)
        guard let remote = current.bindings[owner] else { return false }
        guard remote == observed else { throw OwnershipConflict(owner: owner) }
        if let record, try storage.pendingNetworkRelease(record.id) != nil {
            throw OwnershipConflict(owner: owner)
        }

        let transferred = current.leases[owner] != observed.lease
        if binding == nil || transferred {
            guard let record else { throw OwnershipConflict(owner: owner) }
            try Self.verifyRetiringBinding(observed, record: record, storage: storage, in: current)
        }
        if !transferred {
            let repair = try RecoveryPlanner.attachment(
                owner: owner,
                observed: observed,
                current: current,
                binding: binding,
                lease: lease,
                verifiedStorage: binding == nil
            )
            guard case .detach = repair else { return false }
        }
        try Task.checkCancellation()
        try await detach(observed)
        return true
    }

    func inactiveLease(
        for owner: Owner,
        record: Record,
        storage: any NetworkStore,
        observed: NetworkSnapshot
    ) async throws -> Lease? {
        let state: NetworkSnapshot
        if observed.bindings[owner] != nil || observed.transactions.values.contains(owner.project) {
            state = try await networks.perform(.inspect)
            guard state.instance == observed.instance, state.session == observed.session else {
                throw Problem("Network changed after detach")
            }
        } else {
            state = observed
        }
        guard state.bindings[owner] == nil else { throw Problem("Previous network attachment still present") }
        guard let lease = state.leases[owner] else { return nil }
        guard !state.transactions.values.contains(owner.project),
            !state.provisional.values.joined().contains(lease)
        else { throw Problem("Network decision pending") }
        try Self.verifyOwner(lease, record: record, storage: storage, in: state)
        return lease
    }


    static func prepare(
        _ change: inout NetworkChange,
        networks: any NetworkService,
        storage: any NetworkPreparationStore,
        writer: CandidateWriter? = nil
    ) async throws -> NetworkSnapshot {
        let observed = try await networks.perform(.inspect)
        guard let project = change.desired?.id else { throw Problem("Missing project identity") }

        let order = try nextOrder(for: project, in: observed)
        try Task.checkCancellation()
        let reservation = PrepareReservation(request: change, instance: observed.instance, writer: writer)
        if let writer {
            try writer.reservePreparation(for: change.id) { try storage.bindNetwork(reservation) }
        } else {
            try storage.bindNetwork(reservation)
        }
        try Task.checkCancellation()
        change.instance = observed.instance
        change.order = order
        let prepared = try await networks.perform(.prepare(change))
        try NetworkEpoch(observed).verify(prepared)
        return prepared
    }

    private static func nextOrder(
        for project: ProjectID,
        in state: NetworkSnapshot
    ) throws -> RegistrationOrder {
        let prior = state.registrationNumbers[.project(project), default: 0]
        guard prior < UInt64.max else { throw Problem("Registration sequence exhausted") }
        return RegistrationOrder(session: state.session, number: prior + 1)
    }

    static func retireUnseenPrepare(
        in state: NetworkSnapshot,
        storage: any NetworkDecisionJournal,
        networks: any NetworkService,
        authorize: (TransactionID) throws -> Void
    ) async throws {
        guard let target = try storage.unconfirmedPrepare(), target.instance == state.instance else { return }
        let id = target.transaction
        if let receipt = state.receipts[id] {
            guard receipt.project == target.project, receipt.projectID == target.projectID,
                receipt.decision == .abort
            else { throw Problem("Conflicting network decision for \(id)") }
            return
        }
        if let project = state.transactions[id] {
            guard project == target.project else { throw Problem("Network transaction owner changed") }
            return
        }

        // The project permits just one outstanding declaration. The next number
        // covers its undelivered Prepare even after the original caller has gone.
        let order = try nextOrder(for: target.projectID, in: state)
        try authorize(id)
        let response = try await networks.perform(.cancelPrepare(target, order))
        guard response.instance == target.instance, response.session == order.session else {
            throw Problem("Network changed during cancellation")
        }
    }


    struct Grant: Sendable {
        let lease: Lease
        let pending: NetworkRelease
    }

    struct InterruptedAcquisition: Error {
        let pending: NetworkRelease
        let cause: any Error
    }

    func acquire(
        for owner: Owner,
        record: Record,
        storage: any NetworkStore,
        excluding: [String: Set<String>],
        queue: ResourceQueue,
        waiting: DeclarationWait
    ) async throws -> Grant {
        let revision = try storage.allocationRevision(record.id, matching: nil)
        let definition = try storage.networkDefinition()
        let identity = NetworkOwner.container(definition.declaration.id, record.id)
        var state = try await networks.perform(.inspect)
        let epoch = NetworkEpoch(state)
        if state.registrations[owner] == nil {
            try waiting.validate()
            let request = DefinitionReview(definition, epoch: epoch, networks: networks)
            state = try await request.submit(on: queue).value()
            try waiting.validate()
            try epoch.verify(state)
        }
        guard let registration = state.registrations[owner], registration.identity == identity,
            registration.owner == owner, registration.instance == state.instance,
            registration.requests == record.boot.spec.networks, registration.transaction == nil
        else { throw Problem("Network registration changed: \(owner.service)") }

        var wait = waiting
        var protected = excluding
        let prior = try storage.previousLinks()
        guard cleanup == .clear else { throw OwnershipConflict(owner: owner) }
        var blocked: TransactionID?
        while true {
            try wait.validate()
            let slot = try reserveAllocation(
                registration,
                for: record,
                in: storage,
                revision: revision,
                timing: .launch(wait.window)
            )
            let pending = slot.pending
            let conflict: TransactionID
            do {
                let result = try await slot.acquire(previous: prior, excluding: protected, using: networks)
                try epoch.verify(result)
                guard let other = result.conflicts[owner] else {
                    guard let allocation = result.leases[owner], registration.accepts(allocation)
                    else { throw OwnershipConflict(owner: owner) }
                    return Grant(lease: allocation, pending: pending)
                }
                try storage.resolveNetworkRelease(
                    pending.resolve(.conflict(result), owner: owner, target: record.id)
                )
                conflict = other
            } catch {
                throw InterruptedAcquisition(pending: pending, cause: error)
            }

            guard blocked != conflict else {
                throw Problem("Network decision still unconfirmed: \(conflict)")
            }
            blocked = conflict
            try await wait.resolve(conflict, networks: networks)
            guard try storage.load() == record else { throw Problem("Start was superseded") }
            let current = try storage.networkDefinition()
            guard current.declaration.id == definition.declaration.id else {
                throw Problem("Project changed")
            }
            protected = current.reservations.reserved(excluding: [owner.service])
        }
    }


    package static func notify(
        _ receipt: PendingAcknowledgement,
        for instance: InstanceID? = nil,
        storage: any ProjectJournal,
        networks: any NetworkService
    ) async {
        do {
            if instance == nil || receipt.instance == instance {
                try await networks.perform(.acknowledge(receipt))
            }
            try storage.acknowledge(DeliveredNotice(receipt))
        } catch {
            // A later scan retries only the notice, never the underlying operation.
        }
    }

    package static func deliverNotices(
        for instance: InstanceID,
        storage: any ProjectJournal,
        networks: any NetworkService
    ) async {
        guard let notices = try? storage.pendingAcknowledgements() else { return }
        for notice in notices {
            await notify(notice, for: instance, storage: storage, networks: networks)
        }
    }

    var networks: any NetworkService { access.networkService }

    func detach(_ binding: NetworkBinding) async throws {
        try await access.detach(binding)
    }

    func release(
        _ lease: Lease,
        binding: NetworkBinding?,
        repair: Bool,
        observed prior: NetworkSnapshot? = nil
    ) async throws -> NetworkSnapshot? {
        guard !lease.links.isEmpty else { return nil }
        if repair, let binding {
            let observed: NetworkSnapshot
            if let prior { observed = prior } else { observed = try await networks.perform(.inspect) }
            guard observed.instance == lease.instance, let held = observed.leases[lease.owner] else {
                return observed
            }
            guard held == lease else { throw OwnershipConflict(owner: lease.owner) }
            if let remote = observed.bindings[lease.owner] {
                guard remote == binding else { throw OwnershipConflict(owner: lease.owner) }
                try await detach(remote)
                if prior != nil {
                    // Detaching consumes the previous observation. A delayed
                    // reply cannot authorize a return in a newer session.
                    let detached = try await networks.perform(.inspect)
                    try NetworkEpoch(observed).verify(detached)
                    guard detached.leases[lease.owner] == lease, detached.bindings[lease.owner] == nil else {
                        throw OwnershipConflict(owner: lease.owner)
                    }
                }
            }
        }
        return try await confirmRelease(lease)
    }

    private func confirmRelease(_ lease: Lease) async throws -> NetworkSnapshot {
        let response = try await networks.perform(.release(lease))
        guard response.instance == lease.instance, response.leases[lease.owner] == nil,
            response.bindings[lease.owner] == nil
        else {
            throw OwnershipConflict(owner: lease.owner)
        }
        return response
    }

    mutating func reserveTransfer(
        _ lease: Lease,
        after binding: NetworkBinding?,
        target: ContainerID,
        initiator: UUID,
        window: AllocationWindow,
        in storage: any NetworkStore
    ) throws -> TransferReservation {
        guard let registration = lease.registration,
            case .container(let project, target) = registration.identity,
            let record = try storage.load(), record.id == target,
            registration.owner == Owner(project: storage.project, service: record.service),
            try storage.owns(record, projectID: project), registration.accepts(lease)
        else { throw OwnershipConflict(owner: lease.owner) }

        // A transfer already in the journal belongs to cleanup. Never turn
        // it into a new dispatch by supplying a different deadline.
        guard cleanup.record?.transfer == nil else { throw OwnershipConflict(owner: lease.owner) }
        let revision = try storage.allocationRevision(target, matching: cleanup.record)
        let transfer = LeaseTransfer(registration, initiator: initiator)
        let next = NetworkRelease(lease, binding: binding, transfer: transfer)
        let request = AllocationTransfer(next, for: target, revision: revision, window: window)
        let release = try window.authorized(for: lease.owner) {
            try reserveReturn(.transfer(request, replacing: cleanup.record), in: storage)
        }
        return TransferReservation(
            coordinator: self,
            lease: lease,
            binding: binding,
            authority: AllocationTransfer(release, for: target, revision: revision, window: window),
            storage: storage
        )
    }

    func detachUnregistered(_ lease: Lease, after binding: NetworkBinding?) async throws {
        guard lease.registration == nil, binding == nil || binding?.lease == lease else {
            throw OwnershipConflict(owner: lease.owner)
        }
        if let binding { try await detachPrevious(binding) }
    }

    fileprivate func transition(
        _ lease: Lease,
        after binding: NetworkBinding?,
        transfer: LeaseTransfer
    ) async throws -> Lease? {
        guard let registration = lease.registration, transfer.accepts(registration) else {
            throw OwnershipConflict(owner: lease.owner)
        }
        let operation = transfer.operation
        let state: NetworkSnapshot
        do {
            state = try await networks.perform(.advance(registration, operation, retiring: binding))
        } catch {
            let current = try await networks.perform(.inspect)
            guard current.instance == lease.instance else { throw error }
            guard current.leases[lease.owner] != nil else { return nil }
            guard current.registrations[lease.owner]?.transfer == operation else { throw error }
            state = current
        }

        guard let current = state.leases[lease.owner] else { return nil }
        guard current.id == lease.id,
            current.links == lease.links,
            current.registration?.identity == registration.identity,
            current.registration?.transfer == operation
        else { throw Problem("Lease changed during transfer") }
        if let attached = state.bindings[lease.owner] {
            guard attached == binding else { throw Problem("Attachment changed during transfer") }
            try await detach(attached)
        }
        let verified = try await networks.perform(.inspect)
        guard verified.instance == current.instance, verified.leases[lease.owner] == current,
            verified.bindings[lease.owner] == nil
        else { throw Problem("Network ownership changed before reattachment") }
        return current
    }

    private func detachPrevious(_ binding: NetworkBinding) async throws {
        let lease = binding.lease
        guard !lease.links.isEmpty else { return }
        let snapshot = try await networks.perform(.inspect)
        guard snapshot.instance == lease.instance, snapshot.leases[lease.owner] == lease else {
            throw Problem("Network lease changed before launch: \(lease.owner.service)")
        }
        guard let attached = snapshot.bindings[lease.owner] else { return }
        guard attached == binding else { throw Problem("Attachment owner changed: \(lease.owner.service)") }
        try await detach(binding)
    }
}
