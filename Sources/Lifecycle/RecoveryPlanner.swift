import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI

/// Decisions contain identifiers and immutable facts. Executors retain all handles.
package enum RecoveryPlanner {
    /// Resolving an old command does not itself grant a new launch.
    struct Restoration: Equatable {
        @CaseKind
        enum Action: Equatable {
            case keep
            case requested(TransactionID)
            case policy
            case retry(UUID)
        }

        let action: Action
        let resolving: UUID?

        init(_ action: Action, resolving: UUID? = nil) {
            self.action = action
            self.resolving = resolving
        }
    }

    static func restoration(
        _ observed: Observation,
        restart: RestartIntent?,
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>,
        history: RestartHistory,
        awaitingDecision: Bool,
        stop: StopIntent
    ) throws -> Restoration {
        guard !observed.hasGuest, !observed.removing, let record = observed.prior,
            record.pendingCreation != true, !interrupted.contains(record.id), stop == .none
        else { return Restoration(.keep) }
        guard !awaitingDecision else { throw Problem("Unconfirmed project decision") }

        let policy = record.boot.spec.restart
        switch restart {
        case .requested(let request):
            return Restoration(.requested(request))

        case .dispatched(let attempt):
            guard observed.state == .stopped else { throw Problem("Cannot confirm VM shutdown") }
            if let exit = history.unconsumed {
                guard exit.generation == attempt else { throw Problem("Restart exit generation changed") }
                let retry = !record.manuallyStopped && history.eligibleExit(for: policy) != nil
                return Restoration(retry ? .retry(attempt) : .keep, resolving: attempt)
            }

            let allowed = !record.manuallyStopped && policy.shouldRetry(exit: nil, retries: history.attempts)
            return Restoration(allowed ? .policy : .keep, resolving: attempt)

        case nil:
            guard afterDaemonRestart, observed.exit?.retryAt == nil else { return Restoration(.keep) }
            if !record.manuallyStopped, let exit = history.eligibleExit(for: policy) {
                return Restoration(.retry(exit.generation))
            }
            let allowed = policy.restoreAfterDaemonRestart(manualStop: record.manuallyStopped)
            return Restoration(allowed ? .policy : .keep)
        }
    }

    @CaseKind
    enum AttachmentRepair: Equatable {
        case keep
        case detach(NetworkBinding)
    }

    static func attachment(
        owner: Owner,
        observed: NetworkBinding,
        current: NetworkSnapshot,
        binding: NetworkBinding?,
        lease: Lease?,
        verifiedStorage: Bool
    ) throws -> AttachmentRepair {
        guard current.instance == observed.lease.instance else { throw Problem("Network owner changed") }
        guard let remote = current.bindings[owner] else { return .keep }
        guard remote == observed, remote.lease.owner == owner, current.leases[owner] == remote.lease else {
            throw Problem("Attachment changed during recovery: \(owner.service)")
        }
        if remote != binding {
            guard binding == nil, lease == nil || lease == remote.lease, verifiedStorage else {
                throw Problem("Cannot confirm attachment owner: \(owner.service)")
            }
        }
        return .detach(remote)
    }

    package static func checkNetworkReset(connectedGuests: Bool) throws {
        guard !connectedGuests else {
            throw Problem("Stop connected VMs before resetting network attachments.")
        }
    }

    @CaseKind
    package enum ProjectDecision: Sendable {
        case waitingForNetwork
        case idle
        case abort(TransactionID)
        case commit(TransactionID, removing: [String: ContainerID], stopping: [String: ContainerID])

        package var transaction: TransactionID? {
            switch self {
            case .idle, .waitingForNetwork: nil
            case .abort(let id), .commit(let id, _, _): id
            }
        }

        package var committed: TransactionID? {
            if case .commit(let id, _, _) = self { return id }
            return nil
        }

        package func targets(_ service: String) -> (remove: ContainerID?, stop: ContainerID?) {
            guard case .commit(_, let removing, let stopping) = self else { return (nil, nil) }
            return (removing[service], stopping[service])
        }
    }

    package static func project(
        _ change: NetworkChange,
        committed: Bool,
        removing: [String: ContainerID],
        foreground: [String: ContainerID],
        network: NetworkSnapshot?
    ) throws -> ProjectDecision {
        if change.needsNetwork && network == nil { return .waitingForNetwork }
        if let remote = network?.transactions[change.id], remote != change.project {
            throw Problem("Transaction belongs to another project")
        }
        if let network {
            try validateDecision(change, committed: committed, in: network)
        }
        guard committed else { return .abort(change.id) }
        guard Set(removing.keys).isDisjoint(with: foreground.keys) else {
            throw Problem("Conflicting removal and foreground targets")
        }
        return .commit(change.id, removing: removing, stopping: foreground)
    }


    static func validateDecision(
        _ change: NetworkChange,
        committed: Bool,
        in observed: NetworkSnapshot
    ) throws {
        guard change.needsNetwork, change.instance == observed.instance else { return }
        if let receipt = observed.receipts[change.id] {
            guard receipt.project == change.project, receipt.projectID == change.desired?.id,
                receipt.decision == (committed ? .commit : .abort)
            else {
                throw Problem(
                    "Conflicting decisions for \(change.id). Changes to \(change.project) are isolated."
                )
            }
            return
        }

        guard committed, observed.transactions[change.id] == nil else { return }
        let expected = change.retireProject ? nil : change.desired
        guard observed.declarations[change.project] == expected else {
            throw Problem("Unverified declaration for committed transaction \(change.id)")
        }
    }


    @CaseKind
    enum Resolution: Equatable {
        case commit(TransactionID)
        case abort(TransactionID, retiring: [NetworkBinding])
    }

    static func network(
        project: String,
        snapshot: NetworkSnapshot,
        committed: Set<TransactionID>,
        pendingAbort: TransactionID?,
        expectedCommit: TransactionID?,
        protected: Set<Owner>
    ) throws -> [Resolution] {
        if let id = expectedCommit {
            guard committed.contains(id), snapshot.transactions[id, default: project] == project,
                snapshot.receipts[id]?.decision != .abort
            else {
                throw UnknownDecision(transaction: id)
            }
        }
        if let id = pendingAbort {
            guard !committed.contains(id), snapshot.transactions[id, default: project] == project,
                snapshot.receipts[id]?.decision != .commit
            else {
                throw Problem("Inconsistent network abort \(id)")
            }
        }

        let remote = snapshot.transactions.filter { $0.value == project }.keys
        return remote.sorted { $0.description < $1.description }.map { id in
            if committed.contains(id) { return .commit(id) }
            let retiring =
                id == pendingAbort
                ? abandonedBindings(in: snapshot, project: project, abort: id, protected: protected)
                : []
            return .abort(id, retiring: retiring)
        }
    }

    static func abandonedBindings(
        in state: NetworkSnapshot,
        project: String,
        abort: TransactionID,
        protected: Set<Owner>
    ) -> [NetworkBinding] {
        guard state.transactions[abort] == project else { return [] }
        return state.provisional[abort, default: []].compactMap { lease in
            let owner = lease.owner
            guard owner.project == project, !protected.contains(owner),
                lease.instance == state.instance, state.leases[owner] == lease,
                let binding = state.bindings[owner], binding.lease == lease
            else { return nil }
            return binding
        }
    }


    package static func builder(_ snapshot: NetworkSnapshot, inUse: Bool) throws -> [NetworkCommand] {
        let owner = Owner.builder
        if inUse {
            guard let binding = snapshot.bindings[owner], snapshot.isActive(binding) else {
                throw Problem("Builder network cannot be verified. Restart the builder before recovery.")
            }
            return []
        }
        return try snapshot.builderCleanup()
    }
}
