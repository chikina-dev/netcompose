import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI

/// NetworkCoordinator owns the allocation and binding. These operations
/// run in the controller's slot so a stop cannot release a replacement NIC.
extension Controller {
    var lease: Lease? { network.lease }
    var binding: NetworkBinding? { network.binding }
    var releasePending: Bool { network.cleanup.kind != .clear }
    var savedRelease: NetworkRelease? { network.cleanup.record }

    package func unavailableInterfaces(in state: NetworkSnapshot?) -> [String] {
        if !hasGuest, lease == nil, !releasePending, let state,
            state.leases[owner] != nil || state.bindings[owner] != nil,
            !state.transactions.values.contains(owner.project)
        {
            return ["\(owner.project)/\(owner.service): unclaimed network allocation"]
        }
        guard let spec = restoreBoot?.spec, hasGuest || hasPendingDelivery || lease != nil
        else {
            return []
        }
        let active = state?.leases[owner]
        return spec.networks.compactMap { attachment in
            let name = attachment.network.name
            if let lease, let active, active == lease, active.instance == state?.instance,
                !hasGuest ? state?.bindings[owner] == nil : state?.bindings[owner] == binding,
                active.links.contains(where: { $0.network == name }),
                !hasGuest || state?.names[owner] != nil
            {
                return nil
            }
            return "\(owner.project)/\(owner.service)/\(name)"
        }
    }

    package var hasNetworkGuest: Bool { hasGuest && lease?.links.isEmpty == false }

    package var hasPendingRelease: Bool { releasePending }

    package var releaseExhausted: Bool {
        guard let savedRelease else { return false }
        return savedRelease.retryDelay == nil
    }

    package func requiresNetworkForConfirmation(of disk: ContainerID) -> Bool {
        guard let record, record.id == disk, record.boot.spec.networks.isEmpty,
            !releasePending, !needsNetworkObservation
        else { return true }

        // A VM with no NIC still receives a local, empty lease and binding.
        if let binding, binding.lease != lease { return true }
        guard let lease else { return false }
        return lease.owner != owner || !lease.links.isEmpty || !lease.requests.isEmpty
            || lease.registration != nil
    }

    package var needsNetworkObservation: Bool {
        guard let id = network.unobserved else { return false }
        return record?.id == id
    }

    package func markNetworkUnobserved() {
        guard needsNetworkAdmission else { return }
        network.unobserved = record?.id
    }

    package var needsNetworkAdmission: Bool {
        lease == nil && restoreBoot?.spec.networks.isEmpty == false
    }

    package func validateRestart(in snapshot: NetworkSnapshot) throws {
        guard let lease, snapshot.leases[owner] == lease else {
            throw Problem("Expired network lease: \(owner.service)")
        }
        if !hasGuest {
            guard let attached = snapshot.bindings[owner] else { return }
            if let pending = savedRelease, binding == attached,
                pending.allocation == lease.id, pending.attachment == attached.id,
                attached.lease == lease || pending.provesRetirement(of: attached, on: lease)
            {
                return
            }
        }
        guard hasGuest, let binding, snapshot.isActive(binding) else {
            throw Problem("Cannot verify network for \(owner.service); restart cancelled")
        }
    }

    package func currentLease() -> Lease? { lease }
}


extension Controller {
    package func acquireForLaunch(
        _ work: Work,
        registration: CandidateWriter,
        excluding: [String: Set<String>]
    ) async throws -> Lease? {
        try validate(work)
        let change = work.change
        guard let record = change.prior, case .allocation(let transaction, let member) = registration.key,
            member == CandidateMember(owner.service, record.id)
        else { throw Problem("Missing allocation registration") }
        let current = try journal.candidate(transaction)
        guard registration.belongs(to: current.intent), current.intent.action == change.action,
            change.action == .start || change.action == .restart,
            current.intent.operation == work.command?.submission?.id,
            current.enables(registration.key)
        else { throw Problem("Superseded allocation owner") }
        let window = AllocationWindow(clock: clock, command: work.command, writer: registration)
        try window.validate()
        var required = change.reservation
        if requiresPriorSettlement {
            if let confirmed = try await previouslyTransferred(using: work.permit) {
                try window.validate()
                return confirmed
            }
            try await settlePriorAllocation(for: work, candidate: current)
            required = record.boot.spec.networks
        } else if releasePending, let lease, change.steps.contains(.start) {
            return try await transferLease(lease, using: work.permit, window: window)
        }
        guard let links = required else { return nil }
        if links.isEmpty { return Lease(instance: InstanceID(), owner: owner, links: [], requests: []) }
        return try await acquireNetwork(
            for: record,
            excluding: excluding,
            using: work.permit,
            window: window
        )
    }

    private var requiresPriorSettlement: Bool {
        savedRelease?.transfer != nil || savedRelease?.acquisition != nil
    }

    /// A lost transfer reply leaves an observation to finish, not a new
    /// permission to send the old transfer. The lease itself can survive.
    private func previouslyTransferred(using permit: MutationPermit) async throws -> Lease? {
        guard let pending = savedRelease, let transfer = pending.transfer,
            transfer.initiator == identity, lease != nil
        else { return nil }

        let observed = try await network.networks.perform(.inspect)
        guard observed.leases[owner]?.registration?.transfer == transfer.operation,
            observed.bindings[owner] == nil
        else { return nil }
        try restorePendingRelease(from: observed, using: permit)
        guard let current = lease, savedRelease == pending else { throw OwnershipConflict(owner: owner) }
        try clearRelease(.accepted(current))
        return current
    }

    private func settlePriorAllocation(for work: Work, candidate current: CandidateSnapshot) async throws {
        let authority: AllocationRelease.Authority = current.intent.operation == nil ? .automatic : .explicit
        let claim = try allocationReturn(using: work.permit, origin: authority)
        try await claim.apply(to: self, using: work.permit)
        try work.command?.check()
    }

    private func acquireNetwork(
        for record: Record,
        excluding: [String: Set<String>],
        using permit: MutationPermit,
        window: AllocationWindow
    ) async throws -> Lease {
        guard !hasGuest, lease == nil, !releasePending else { throw OwnershipConflict(owner: owner) }
        try checkLaunch()
        do {
            let grant = try await network.acquire(
                for: owner,
                record: record,
                storage: networkStore,
                excluding: excluding,
                queue: launches.resources,
                waiting: DeclarationWait(events: launches.declarations, window: window)
            )
            network.cleanup = .tracked(grant.pending)
            network.lease = grant.lease
            do {
                try clearRelease(.accepted(grant.lease))
                return grant.lease
            } catch {
                network.lease = nil
                throw NetworkCoordinator.InterruptedAcquisition(pending: grant.pending, cause: error)
            }
        } catch let interrupted as NetworkCoordinator.InterruptedAcquisition {
            network.cleanup = .tracked(interrupted.pending)
            do {
                try await Task {
                    try await self.cancelAcquisition(interrupted.pending, using: permit)
                }
                .value
            } catch {
                scheduleRelease()
            }
            throw interrupted.cause
        }
    }

    func prepareRetryNetwork(
        for record: Record,
        using permit: MutationPermit,
        window: AllocationWindow
    ) async throws {
        try requireMutation(permit)
        let state = try await network.networks.perform(.inspect)
        try window.validate()
        if let lease, lease.instance != state.instance {
            try restorePendingRelease(from: state, using: permit)
            network.lease = nil
            network.binding = nil
        }
        if lease == nil {
            _ = try await acquireNetwork(
                for: record,
                excluding: [:],
                using: permit,
                window: window
            )
        }
    }

    /// A verified cold start establishes VM absence. The saved return,
    /// when present, still owns its deadline and the right to detach.
    package func coldAttachmentObservation(_ prior: NetworkSnapshot) async throws -> NetworkSnapshot {
        guard savedRelease == nil else { return prior }
        try await reconcileAttachment(prior)
        let current = try await network.networks.perform(.inspect)
        try NetworkEpoch(prior).verify(current)
        guard current.bindings[owner] == nil else { throw OwnershipConflict(owner: owner) }
        return current
    }

    /// A proposed inventory can wake the owner. Before it can discharge a
    /// stored lease, the owner needs matching evidence from its own peer.
    func verifyUnheldObservation(
        _ proposed: NetworkSnapshot,
        startup: NetworkSession.Ready? = nil,
        using permit: MutationPermit
    ) async throws {
        guard let record, proposed.leases[owner] == nil, proposed.bindings[owner] == nil else { return }
        let release = savedRelease
        let held = try networkStore.heldAllocation(record.id)
        guard release != nil || held != nil else { return }
        if startup?.takeAbsence(for: owner, matching: proposed, from: network.networks) == true { return }

        let current = try await network.networks.readOnlySnapshot()
        try requireMutation(permit)
        try NetworkEpoch(proposed).verify(current)
        guard !hasGuest, self.record?.id == record.id, savedRelease == release,
            try networkStore.heldAllocation(record.id) == held,
            current.bindings[owner] == nil, current.leases[owner] == nil,
            current.transactions.filter({ $0.value == owner.project })
                == proposed.transactions.filter({ $0.value == owner.project })
        else { throw OwnershipConflict(owner: owner) }
    }

    func reconcileDetachedNetwork(_ snapshot: NetworkSnapshot, using permit: MutationPermit) async throws {
        try requireMutation(permit)
        guard !hasGuest else { return }
        // A pending acquisition belongs to the allocation owner. Observing
        // a detached VM cannot choose the authority for cancelling it.
        guard savedRelease?.acquisition == nil else { return }
        try await verifyUnheldObservation(snapshot, using: permit)
        try restorePendingRelease(from: snapshot, using: permit)
        try confirmUnheldAllocation(in: snapshot)
        // The outstanding cleanup owns the detach, including its durable
        // deadline. Observation alone cannot authorize another send.
        guard savedRelease == nil else { return }
        if let prior = lease ?? binding?.lease, prior.instance != snapshot.instance {
            network.lease = nil
            network.binding = nil
            network.cleanup = .clear
        }
        guard let observed = snapshot.bindings[owner] else {
            if releasePending, let lease, snapshot.leases[owner] != lease {
                network.lease = nil
                network.binding = nil
                network.cleanup = .clear
            }
            return
        }

        if try await network.reconcileAttachment(
            observed,
            for: owner,
            record: record,
            storage: networkStore,
            epoch: NetworkEpoch(snapshot),
            on: launches.resources
        ) {
            if let lease, snapshot.provisional.values.joined().contains(lease) {
                network.lease = nil
                network.cleanup = .clear
            }
            network.binding = nil
        }
    }
}


extension Controller {
    func restorePendingRelease(from observed: NetworkSnapshot, using permit: MutationPermit) throws {
        try requireMutation(permit)
        guard let pending = savedRelease, pending.acquisition == nil, !hasGuest else { return }
        guard pending.instance == observed.instance, let active = observed.leases[owner] else {
            guard observed.bindings[owner] == nil, observed.leases[owner] == nil else {
                throw OwnershipConflict(owner: owner)
            }
            try clearRelease(.absent(observed))
            network.lease = nil
            network.binding = nil
            return
        }

        guard let record, pending.accepts(active)
        else { throw OwnershipConflict(owner: owner) }
        try NetworkCoordinator.verifyOwner(active, record: record, storage: networkStore, in: observed)
        if let attached = observed.bindings[owner] {
            guard attached.id == pending.attachment,
                attached.lease == active || pending.provesRetirement(of: attached, on: active)
            else { throw OwnershipConflict(owner: owner) }
        }
        network.binding = observed.bindings[owner]
        network.lease = active
    }

    /// Discovery makes the lease visible to recovery. Only an actual
    /// dispatch starts the retry clock, even if the observer is replaced.
    func retainDiscoveredLease(_ allocation: Lease, using permit: MutationPermit) throws {
        try requireMutation(permit)
        guard let record, !hasGuest, savedRelease == nil else { throw OwnershipConflict(owner: owner) }
        try network.reserveReturn(
            .retain(allocation, binding: binding, for: record.id, clock: clock),
            in: networkStore
        )
        scheduleRelease()
    }

    func retainForCleanup(_ allocation: Lease, using permit: MutationPermit) throws {
        try requireMutation(permit)
        guard let record, restoreBoot != nil else { return }
        if savedRelease == nil { try recordReturn(allocation, for: record.id) }
        scheduleRelease()
    }

    private func recordReturn(_ allocation: Lease, for target: ContainerID) throws {
        let release = NetworkRelease(allocation, binding: binding)
        try network.reserveReturn(
            .begin(release, for: target, replacing: nil, clock: clock),
            in: networkStore
        )
    }

    func needsCleanup(
        _ pending: NetworkRelease,
        observed: NetworkSnapshot,
        using permit: MutationPermit
    ) throws -> Bool {
        try requireMutation(permit)
        guard !hasGuest, savedRelease == pending else { throw OwnershipConflict(owner: owner) }
        switch pending.operation {
        case .cancel(let attempt):
            guard let record, attempt.owner == owner, case .container(_, record.id) = attempt.identity else {
                throw OwnershipConflict(owner: owner)
            }
            if try attempt.next(in: observed, instance: pending.instance) == .complete {
                try clearRelease(.absent(observed))
                return false
            }
        case .release, .transfer:
            try restorePendingRelease(from: observed, using: permit)
        }
        return savedRelease != nil
    }

    /// A daemon restart may lose the reply to an otherwise successful
    /// release. Never send a second release just to clear the local owner.
    func confirmUnheldAllocation(in state: NetworkSnapshot) throws {
        guard let record, !hasGuest, savedRelease == nil,
            state.leases[owner] == nil, state.bindings[owner] == nil,
            state.transactions.values.contains(owner.project) == false,
            let held = try networkStore.heldAllocation(record.id)
        else { return }
        guard lease == nil || lease == held, binding == nil || binding?.lease == held else {
            throw OwnershipConflict(owner: owner)
        }
        try finishAllocation(held, in: state)
        network.binding = nil
        network.lease = nil
    }

    private func finishAllocation(_ held: Lease, in state: NetworkSnapshot) throws {
        // A provisional lease can outlive an aborted creation. Its
        // transaction owns the withdrawal until a disk is assigned.
        guard let record, record.pendingCreation != true,
            try networkStore.heldAllocation(record.id) != nil
        else { return }
        let release = NetworkRelease(held, binding: binding)
        let receipt = try release.resolve(.absent(state), owner: owner, target: record.id)
        try networkStore.finishAllocation(receipt)
    }

    func clearRelease(_ evidence: NetworkRelease.Evidence) throws {
        guard let record, let pending = savedRelease else { throw OwnershipConflict(owner: owner) }
        let receipt = try pending.resolve(evidence, owner: owner, target: record.id)
        try networkStore.resolveNetworkRelease(receipt)
        network.cleanup = .clear
        cancelReleaseTimer()
    }


    /// Every automatic caller consumes the same durable allowance. A fresh
    /// observation can still settle a release after its last attempt.
    func reserveCleanup(
        _ pending: NetworkRelease,
        using permit: MutationPermit
    ) async throws -> (pending: NetworkRelease, observed: NetworkSnapshot)? {
        try requireMutation(permit)
        guard !hasGuest, savedRelease == pending, let record,
            try networkStore.pendingNetworkRelease(record.id) == pending
        else {
            throw OwnershipConflict(owner: owner)
        }
        do {
            let observed = try await network.networks.perform(.inspect)
            guard try needsCleanup(pending, observed: observed, using: permit) else { return nil }
            try Task.checkCancellation()
            let next = try network.reserveReturn(
                .retry(pending, for: record.id, clock: clock),
                in: networkStore
            )
            return (next, observed)
        } catch {
            scheduleRelease()
            throw error
        }
    }

    func allocationObservation(_ permit: MutationPermit) throws -> AllocationRelease.Observation {
        try requireMutation(permit)
        guard !hasGuest else { throw Problem("Cannot release a live VM's network") }
        return .init(
            identity: identity,
            target: record?.id,
            owner: owner,
            pending: savedRelease,
            allocation: lease ?? binding?.lease,
            binding: binding,
            hasLease: lease != nil,
            unresolved: releasePending
        )
    }

    func observeAllocation(_ expected: NetworkRelease, using permit: MutationPermit) async throws {
        try requireMutation(permit)
        guard !hasGuest, savedRelease == expected else { throw OwnershipConflict(owner: owner) }
        let state = try await network.networks.perform(.inspect)
        guard savedRelease == expected else { throw OwnershipConflict(owner: owner) }
        try restorePendingRelease(from: state, using: permit)
    }

    func cancelAcquisition(
        _ expected: NetworkRelease,
        observed: NetworkSnapshot? = nil,
        using permit: MutationPermit
    ) async throws {
        try requireMutation(permit)
        guard !hasGuest, let record, savedRelease == expected else { throw OwnershipConflict(owner: owner) }
        let pending: NetworkRelease
        if expected.attempts == 0, expected.retryAt == nil {
            pending = try network.reserveReturn(
                .cancel(expected, for: record.id, clock: clock),
                in: networkStore
            )
        } else {
            pending = expected
        }
        let state = try await network.cancel(pending, for: owner, id: record.id, observed: observed)
        try clearRelease(.absent(state))
    }

    func returnAllocation(
        _ allocation: Lease,
        pending: NetworkRelease?,
        repair: Bool,
        observed: NetworkSnapshot? = nil,
        using permit: MutationPermit
    ) async throws {
        try requireMutation(permit)
        guard !hasGuest, (lease ?? binding?.lease) == allocation, savedRelease == pending else {
            throw OwnershipConflict(owner: owner)
        }
        if let pending, pending.awaitingFirstReturn {
            guard let record else { throw OwnershipConflict(owner: owner) }
            try network.reserveReturn(
                .dispatch(pending, for: record.id, clock: clock),
                in: networkStore
            )
        }
        if !releasePending { network.cleanup = .unconfirmed }
        // A provisional lease still belongs to its transaction. A committed
        // lease needs its own durable deadline before the first return.
        if pending == nil, let record, record.pendingCreation != true, !allocation.links.isEmpty,
            let held = try networkStore.heldAllocation(record.id)
        {
            guard held == allocation else { throw OwnershipConflict(owner: owner) }
            try recordReturn(allocation, for: record.id)
        }
        do {
            let state = try await network.release(
                allocation,
                binding: binding,
                repair: repair,
                observed: observed
            )
            if savedRelease != nil {
                guard let state else { throw OwnershipConflict(owner: owner) }
                try clearRelease(.absent(state))
            } else {
                if let state { try finishAllocation(allocation, in: state) }
                network.cleanup = .clear
                cancelReleaseTimer()
            }
        } catch {
            try retainForCleanup(allocation, using: permit)
            throw error
        }

        network.lease = nil
        network.binding = nil
    }

    package func reviewAbort(_ id: TransactionID) async throws {
        try await Reconciler.drainAbort(
            matching: id,
            storage: journal,
            networks: networkService
        )
    }

    package func outstandingAllocation() async throws -> AllocationRelease? {
        guard releasePending else { return nil }
        return try await Self.withMutations([self]) { slots in
            try await allocationReturn(using: slots.permit(for: self), origin: .automatic)
        }
    }

    func finishPendingRelease(before action: Action, using permit: MutationPermit) async throws {
        try requireMutation(permit)
        guard action != .stop, releasePending else { return }
        if requiresPriorSettlement, action == .start || action == .restart { return }
        if savedRelease?.acquisition == nil, action == .start || action == .restart || action == .down {
            let snapshot = try await network.networks.perform(.inspect)
            try restorePendingRelease(from: snapshot, using: permit)
            if let lease, lease.registration != nil, snapshot.leases[owner] == lease {
                // The transaction takes custody only at commit. Until then
                // the original return and its deadline remain authoritative.
                return
            }
        }
        try await allocationReturn(using: permit, origin: .automatic).apply(to: self, using: permit)
    }


    func transferLease(
        _ current: Lease,
        using permit: MutationPermit,
        window: AllocationWindow
    ) async throws -> Lease {
        try requireMutation(permit)
        guard let record else { throw OwnershipConflict(owner: owner) }
        if current.registration == nil {
            try await network.detachUnregistered(current, after: binding)
            network.binding = nil
            return current
        }

        do {
            let reservation = try network.reserveTransfer(
                current,
                after: binding,
                target: record.id,
                initiator: identity,
                window: window,
                in: networkStore
            )
            guard let updated = try await reservation.deliver() else {
                throw Problem("Lost lease during restart: \(owner.service)")
            }
            network.lease = updated
            network.binding = nil
            if savedRelease != nil { try clearRelease(.accepted(updated)) }
            return updated
        } catch {
            cancelReleaseTimer()
            scheduleRelease()
            throw error
        }
    }
}


/// Both candidate and independent attachments consume the same registered
/// lease. Re-observing a transferred lease cannot transfer it a second time.
enum AllocationResource {
    static func attachment(
        for request: Controller.VMDeclaration,
        on member: isolated Controller,
        using permit: MutationPermit,
        registration: CandidateWriter? = nil
    ) async throws -> Lease {
        try member.verifyVMOwner(request, using: permit)
        let window = AllocationWindow(clock: member.clock, dispatch: request, registration: registration)
        if case .retry = request.reason {
            if !request.record.boot.spec.networks.isEmpty {
                try await member.prepareRetryNetwork(
                    for: request.record,
                    using: permit,
                    window: window
                )
            } else if member.lease == nil {
                member.network.lease = Lease(
                    instance: InstanceID(),
                    owner: member.owner,
                    links: [],
                    requests: []
                )
            }
        }
        guard let current = member.lease else { throw Problem("Missing VM allocation") }
        if member.binding?.lease == current {
            guard request.transaction == nil || registration != nil else {
                throw Problem("Missing transfer owner")
            }
            _ = try await member.transferLease(current, using: permit, window: window)
        }
        try member.verifyVMOwner(request, using: permit)
        guard let lease = member.lease else { throw Problem("Network allocation expired") }
        return lease
    }
}
