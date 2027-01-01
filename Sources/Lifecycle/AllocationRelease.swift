import Domain
import Foundation
import NetworkAPI

/// An allocation delivery is bound to the original disk, lease and cleanup
/// revision. A successor with the same service name cannot accept it.
package struct AllocationRelease: Sendable {
    enum Authority: Sendable {
        case automatic
        case explicit
        case stop(StopReturnGrant)
    }

    struct Observation: Sendable, Equatable {
        let identity: UUID
        let target: ContainerID?
        let owner: Owner
        let pending: NetworkRelease?
        let allocation: Lease?
        let binding: NetworkBinding?
        let hasLease: Bool
        let unresolved: Bool
    }

    private let original: Observation
    private let authority: Authority
    private let repair: Bool
    private let finishingRecovery: Bool

    init(_ original: Observation, authority: Authority, repair: Bool, finishingRecovery: Bool) {
        self.original = original
        self.authority = authority
        self.repair = repair
        self.finishingRecovery = finishingRecovery
    }

    /// The inventory retains only an observation, never a slot from the VM decision.
    package func deliver(to member: Controller, withdrawing transaction: TransactionID? = nil) async throws {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            if let transaction {
                try member.journal.checkWithdrawal(transaction, owner: member.owner)
                guard try await member.allocationObservation(permit) == original else {
                    throw OwnershipConflict(owner: original.owner)
                }
            }
            do {
                try await apply(to: member, using: permit)
            } catch {
                // The allocation journal keeps the failed return. Independent
                // disk compensation can proceed after the VM has retired.
                guard transaction != nil else { throw error }
                try await member.noteAllocationFailure(error, using: permit)
            }
        }
    }

    package var target: ContainerID? { original.target }

    package func prepare(_ member: Controller, for action: Action) async throws {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            let state = try await member.allocationObservation(permit)
            guard state == original else {
                if state.identity == original.identity, state.target == original.target, !state.unresolved {
                    return
                }
                throw OwnershipConflict(owner: original.owner)
            }
            try await member.finishPendingRelease(before: action, using: permit)
        }
    }

    package func settleStop(_ item: Work) async throws -> ContainerStatus {
        let member = item.controller
        try await member.validate(item)
        do {
            try await apply(to: member, using: item.permit)
        } catch let conflict as OwnershipConflict {
            throw conflict
        } catch {
            let state = try await member.allocationObservation(item.permit)
            guard let id = state.target, let pending = state.pending,
                try member.networkStore.pendingNetworkRelease(id) == pending
            else {
                throw Problem(
                    "VM stopped, could not persist network cleanup for \(member.owner.service): \(error)"
                )
            }
            throw PendingNetworkRelease(details: ["\(member.owner.service): \(error)"])
        }
        return await member.status
    }

    /// Inspection and conditional reservation are part of the allocation
    /// owner's dispatch boundary. Each delivery permits at most one return.
    func apply(to owner: isolated Controller, using permit: MutationPermit) async throws {
        try await reconcile(to: owner, using: permit)
        guard finishingRecovery, let id = original.target else { return }

        try owner.finishInactiveAllocation(id, using: permit)
    }

    private func reconcile(to owner: isolated Controller, using permit: MutationPermit) async throws {
        let latest = try owner.allocationObservation(permit)
        guard latest == original else {
            // A queued exit can finish the same return after stop observed
            // VM absence. Accept its evidence, never send a stale return.
            guard latest.identity == original.identity, latest.owner == original.owner,
                let target = original.target, latest.target == target,
                let released = original.allocation, latest.allocation == nil,
                !latest.unresolved, !owner.needsNetworkObservation,
                try owner.networkStore.pendingNetworkRelease(target) == nil,
                try owner.networkStore.heldAllocation(target) == nil
            else { throw OwnershipConflict(owner: original.owner) }
            // A NIC-free VM has a local placeholder. It never acquired
            // a networkd identity, so the local owner's absence is final.
            if released.links.isEmpty, released.requests.isEmpty,
                original.pending == nil, owner.record?.boot.spec.networks.isEmpty == true
            {
                return
            }
            let snapshot = try await owner.networkService.readOnlySnapshot()
            guard snapshot.instance == released.instance, snapshot.leases[latest.owner] == nil,
                snapshot.bindings[latest.owner] == nil
            else { throw OwnershipConflict(owner: latest.owner) }
            return
        }

        var observed: NetworkSnapshot?
        if let prior = original.pending {
            let pending: NetworkRelease
            switch authority {
            case .automatic where !prior.awaitingFirstReturn:
                guard let charged = try await owner.reserveCleanup(prior, using: permit) else { return }
                pending = charged.pending
                observed = charged.observed
            case .stop(let grant):
                guard let target = original.target else { throw OwnershipConflict(owner: original.owner) }
                try grant.consume(target)
                pending = prior
            case .automatic, .explicit:
                pending = prior
            }
            if pending.acquisition != nil {
                try await owner.cancelAcquisition(pending, observed: observed, using: permit)
                return
            }
            if observed == nil, pending.transfer != nil || !original.hasLease {
                try await owner.observeAllocation(pending, using: permit)
            }
        }

        let current = try owner.allocationObservation(permit)
        guard current.target == original.target else { throw OwnershipConflict(owner: original.owner) }
        if let lease = current.allocation {
            try await owner.returnAllocation(
                lease,
                pending: current.pending,
                repair: repair,
                observed: observed,
                using: permit
            )
        } else if current.unresolved {
            throw OwnershipConflict(owner: original.owner)
        }
    }
}

package struct InactiveAllocation: Sendable {
    package let target: ContainerID
    package let revision: UInt64

    fileprivate init(_ target: ContainerID, revision: UInt64) {
        self.target = target
        self.revision = revision
    }
}

extension Controller {
    /// A failed final write leaves an observation obligation. Re-reading
    /// absence can settle it without issuing another release.
    func finishInactiveAllocation(_ id: ContainerID, using permit: MutationPermit) throws {
        let result = try allocationObservation(permit)
        guard result.target == id, result.allocation == nil, !result.unresolved else {
            throw OwnershipConflict(owner: owner)
        }
        network.unobserved = id
        let revision = try networkStore.allocationRevision(id, matching: nil)
        try networkStore.finishAllocationRecovery(InactiveAllocation(id, revision: revision))
        network.unobserved = nil
    }

    func allocationReturn(
        using permit: MutationPermit,
        origin: AllocationRelease.Authority = .automatic,
        repair: Bool = true,
        finishingRecovery: Bool = false
    ) throws -> AllocationRelease {
        try AllocationRelease(
            allocationObservation(permit),
            authority: origin,
            repair: repair,
            finishingRecovery: finishingRecovery
        )
    }
}


extension AllocationRelease {
    /// A failed dispatch may still own a guest. Only the allocation owner
    /// can join an absence observation with the exact attachment it supplied.
    static func unused(_ lease: Lease, target: ContainerID, on member: Controller) async throws -> Self? {
        try await Controller.withMutations([member]) { slots in
            try await unused(lease, target: target, on: member, using: slots.permit(for: member))
        }
    }

    private static func unused(
        _ lease: Lease,
        target: ContainerID,
        on member: isolated Controller,
        using permit: MutationPermit
    ) throws -> Self? {
        guard !member.hasGuest else { return nil }
        let current = try member.allocationObservation(permit)
        guard current.target == target, current.allocation == lease, current.hasLease else { return nil }
        // A scan must see the obligation even if delivery of the return is
        // lost. The existing ownership row protects the lease across restart.
        if !lease.links.isEmpty, !current.unresolved { member.network.cleanup = .unconfirmed }
        return try member.allocationReturn(using: permit, repair: false)
    }

    static func settleUnused(on member: isolated Controller, using permit: MutationPermit) async {
        do {
            try await member.allocationReturn(using: permit, repair: false).apply(to: member, using: permit)
        } catch {
            try? member.noteAllocationFailure(error, using: permit)
        }
    }
}
