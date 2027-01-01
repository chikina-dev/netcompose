import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// A declaration can outlive the workspace. Both an immediate down and a
/// periodic scan bind the notice to the same release and owner.
struct DeclarationRelease: ResourceReconciliation {
    let driver: DeclarationDriver
    var release: SubnetRelease { driver.release }

    func nextProposal() throws -> SubnetRelease? { try driver.pending() ? release : nil }

    func apply(_ key: SubnetRelease) async throws {
        guard key == release else { throw Problem("Foreign network retirement") }
        try await driver.deliver()
    }

    func resolve() throws {
        guard try !driver.pending() else { throw Problem("Network retirement pending") }
    }
}


/// Reconcile a frozen set of decisions with the current owners. Receipts
/// below are local to one scan. Losing them only causes another observation.
struct DecisionReview: ResourceReconciliation {
    enum Proposal: Hashable, Sendable {
        case disconnected(TransactionID)
        case activation
        case attachment
        case network
        case foregroundAllocation
        case foreground(TransactionID)
        case stopped(TransactionID)
        case publication(TransactionID)
        case owners
        case project(TransactionID)
    }

    let launches: LaunchScope
    let queue: ResourceQueue
    let storage: any ManagedStorage
    let identity: ProjectID?
    let store: any LifecycleStorage
    let networks: any NetworkService
    let driver: NetworkReviewDriver
    let operations: [any ProjectOperation]
    let localConfirmation: TransactionID?
    let members: [Controller]
    let inspection: NetworkInspection?
    private var snapshot: NetworkSnapshot? { inspection?.snapshot }
    let inherited: ColdDecisions?
    let disconnected: TransactionID?
    let intent: Controller.ReconciliationIntent
    var protected: Set<Owner>
    private(set) var observed = Set<Proposal>()
    private(set) var confirmation: ConfirmedCommit?
    private(set) var failures = [String]()
    private(set) var stopping: StopReceipts?
    private(set) var pending: [ResourceResult<Void>] = []
    private(set) var networkResult: ResourceResult<Reconciler.NetworkConfirmation?>? = nil

    private var global: (any ProjectOperation)? { operations.first { $0.localTargets == nil } }

    // Validate the complete inventory on every read, even when only a
    // disjoint local transaction is eligible to publish and finish.
    private var selected: [any ProjectOperation] {
        guard let localConfirmation else { return operations }
        return operations.filter { $0.change.id == localConfirmation }
    }

    private func local(_ member: Controller) -> (any ProjectOperation)? {
        selected.first { $0.localTargets?[member.owner.service] != nil }
    }

    private func currentDecision() throws -> RecoveryPlanner.ProjectDecision {
        let current = try storage.outstandingOperations()
        let pending = operations.filter { !observed.contains(.project($0.change.id)) }
        let owner = try storage.projectIdentity()
        let retired = owner == nil && pending.isEmpty && global?.change.retireProject == true
        guard owner == identity || retired, current.count == pending.count,
            Set(current.map { $0.change.id }).count == current.count,
            Set(pending.map { $0.change.id }).count == pending.count,
            pending.allSatisfy({ prior in
                current.contains {
                    $0.change == prior.change && $0.committed == prior.committed
                        && $0.localTargets == prior.localTargets && $0.creating == prior.creating
                        && $0.foreground == prior.foreground
                }
            })
        else { throw Problem("Project decisions changed during review") }
        if localConfirmation != nil { return .idle }
        return try global?.resolution(in: snapshot) ?? .idle
    }

    /// At cold open there are no live members to settle. A disjoint local
    /// decision can finish on its own evidence before network reconciliation.
    private func inheritedLocalDecision() throws -> TransactionID? {
        guard let inherited, members.isEmpty, localConfirmation == nil, operations.count > 1 else {
            return nil
        }
        for op in operations {
            let id = op.change.id
            guard inherited.contains(id), !observed.contains(.project(id)),
                let targets = op.independentTargets(among: operations)
            else { continue }

            guard let membership = try store.membership(project: storage.project), membership.id == identity,
                snapshot?.transactions[id] == nil,
                targets.allSatisfy({ name, disk in
                    let owner = Owner(project: storage.project, service: name)
                    return membership[name] == .assigned(disk) && !protected.contains(owner)
                        && snapshot?.bindings[owner] == nil
                })
            else { throw UnknownDecision(transaction: id) }
            return id
        }
        return nil
    }

    private func next(_ decision: RecoveryPlanner.ProjectDecision) throws -> Proposal? {
        if let local = try inheritedLocalDecision() { return .project(local) }
        if let disconnected, !observed.contains(.disconnected(disconnected)) {
            return .disconnected(disconnected)
        }
        if case .waitingForNetwork = decision { return nil }
        if !observed.contains(.activation) { return .activation }
        if snapshot != nil {
            if !observed.contains(.attachment) { return .attachment }
            if localConfirmation == nil, !observed.contains(.network) { return .network }
        }
        if let confirmation, let foreground = global?.foreground, !foreground.isEmpty, !members.isEmpty {
            if !observed.contains(.foregroundAllocation) { return .foregroundAllocation }
            if !observed.contains(.foreground(confirmation.id)) { return .foreground(confirmation.id) }
            if stopping != nil { return .stopped(confirmation.id) }
        }
        for op in selected where op.committed && inherited?.contains(op.change.id) != true {
            let key = Proposal.publication(op.change.id)
            if !observed.contains(key), op.localTargets != nil || confirmation != nil { return key }
        }
        if !observed.contains(.owners) { return .owners }
        guard failures.isEmpty else { throw Problem(failures.joined(separator: ", ")) }
        for op in selected where !observed.contains(.project(op.change.id)) {
            return .project(op.change.id)
        }
        return nil
    }

    func nextProposal() throws -> Proposal? { try next(currentDecision()) }

    func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        if case .stopped = proposal, let stopping { return await queue.pending(stopping.receipts) }
        if let networkResult { return await queue.pending([networkResult]) }
        return await queue.pending(pending)
    }

    private func operation(_ id: TransactionID) throws -> any ProjectOperation {
        guard let op = operations.first(where: { $0.change.id == id }), op.change.project == storage.project
        else { throw UnknownDecision(transaction: id) }
        return op
    }

    private func receipt(_ member: Controller) throws -> ConfirmedCommit? {
        guard let local = local(member) else { return confirmation }
        return local.committed ? try Reconciler.localCommit(local.change, storage: storage) : nil
    }

    /// A foreground disconnect can be inherited before the workspace
    /// has constructed controllers. Verify those disks against membership
    /// and admit them in the same group as the live owners.
    private func stopDisconnected(_ foreground: [String: ContainerID]) throws {
        guard let membership = try store.membership(project: storage.project), membership.id == identity
        else {
            throw StopSuperseded()
        }
        var live = [(Controller, Record)]()
        var cold = [String: ContainerID]()
        for (service, id) in foreground {
            let file = try store.files(project: storage.project, service: service)
            guard let record = try file.load(), record.id == id else {
                throw Problem("Cannot verify foreground owner for \(storage.project)/\(service)")
            }
            if record.manuallyStopped { continue }
            if let member = members.first(where: { $0.owner.service == service }) {
                live.append((member, record))
            } else {
                cold[service] = id
            }
        }

        guard !live.isEmpty || !cold.isEmpty else { return }
        let unavailable = cold.isEmpty ? nil : try VerifiedStops(targets: cold, membership: membership)
        let selection = try StopSelection(live, in: launches, including: unavailable, request: nil)
        _ = try selection.submit(to: storage, in: launches)
    }

    mutating func apply(_ key: Proposal) async throws {
        try Task.checkCancellation()
        let decision = try currentDecision()
        guard try next(decision) == key else { throw Problem("Stale decision observation") }
        switch key {
        case .disconnected(let id):
            let op = try operation(id)
            guard op.committed, let foreground = op.foreground,
                try storage.foregroundTargets(id) == foreground
            else { throw Problem("Foreground owner changed") }
            try stopDisconnected(foreground)

        case .activation:
            let entries = members.compactMap { member -> (ResourceQueue.Key, ActivationReview)? in
                guard let op = local(member) ?? global else { return nil }
                let id = op.change.id
                let review = ActivationReview(member, id: id, committed: op.committed)
                return (.settlement(id, member.identity), review)
            }
            if try await schedule(entries) { return }

        case .attachment:
            guard let snapshot else { throw Problem("Network observation missing") }
            if pending.isEmpty {
                var entries = [(ResourceQueue.Key, ContainerReview)]()
                for member in members {
                    if decision.targets(member.owner.service).remove != nil, await !member.hasNetworkGuest {
                        continue
                    }
                    entries.append(
                        (.containerReview(member.identity), await member.attachmentReview(snapshot))
                    )
                }
                if try await schedule(entries) { return }
            } else {
                try await collect()
            }
            for member in members where await member.hasNetworkGuest { protected.insert(member.owner) }

        case .network:
            guard let inspection else { throw Problem("Network observation missing") }
            if let networkResult {
                guard let result = await networkResult.observation() else { return }
                confirmation = try result.get()?.confirmed(in: storage)
                self.networkResult = nil
            } else {
                let owner = NetworkDecisionReview(
                    inspection: inspection,
                    driver: driver,
                    protected: protected,
                    decision: decision
                )
                networkResult = try await queue.submit(owner, as: .networkReview(storage.project, identity))
                return
            }

        case .foregroundAllocation:
            let entries = members.compactMap { member -> (ResourceQueue.Key, ForegroundObservation)? in
                guard global?.foreground?[member.owner.service] != nil else { return nil }
                let review = ForegroundObservation(member: member, networks: networks)
                return (.allocationReview(member.identity), review)
            }
            if try await schedule(entries) { return }

        case .foreground(let id):
            guard let confirmation, confirmation.id == id, let targets = global?.foreground else {
                throw UnknownDecision(transaction: id)
            }
            let stop = try await StopReconciliation.admitForeground(
                confirmation,
                targets: targets,
                among: members
            )
            stopping = try await stop.enqueue(on: queue)

        case .stopped(let id):
            guard let confirmation, confirmation.id == id, let stopping else {
                throw UnknownDecision(transaction: id)
            }
            guard let result = await stopping.read() else { return }
            _ = try result.get()
            self.stopping = nil

        case .publication(let id):
            let op = try operation(id)
            do {
                let proof: ConfirmedCommit
                if op.localTargets != nil {
                    proof = try Reconciler.localCommit(op.change, storage: storage)
                } else if let confirmation, confirmation.id == id {
                    proof = confirmation
                } else {
                    throw UnknownDecision(transaction: id)
                }
                let publication = PublicationReview(proof: proof, members: members, networks: networks)
                if try await schedule([(.publicationReview(id), publication)]) { return }
            } catch {
                guard op.localTargets != nil else { throw error }
                failures.append(String(describing: error))
            }

        case .owners:
            if !pending.isEmpty {
                try await collect(reporting: members)
            } else if !members.isEmpty {
                let requests = try members.map { member in
                    let target = decision.targets(member.owner.service)
                    return OwnerReview(
                        member: member,
                        transaction: local(member)?.change.id ?? decision.transaction,
                        proof: try receipt(member),
                        removing: target.remove,
                        foreground: target.stop,
                        snapshot: snapshot,
                        intent: intent
                    )
                }
                pending = try await queue.registerReviews(requests)
                return
            }

        case .project(let id):
            try Reconciler.finishRecovery(
                [operation(id)],
                confirmation: confirmation,
                storage: storage,
                inherited: inherited
            )
        }
        observed.insert(key)
    }

    private mutating func schedule<Scope: ResourceReconciliation>(
        _ entries: [(ResourceQueue.Key, Scope)]
    ) async throws -> Bool where Scope.Result == Void {
        if !pending.isEmpty {
            try await collect()
            return false
        }
        guard !entries.isEmpty else { return false }
        pending = try await queue.submitGroup(entries, cancellation: CancellationFence(), notice: nil)
        return true
    }

    private mutating func collect(reporting owners: [Controller]? = nil) async throws {
        defer { pending = [] }
        for (index, receipt) in pending.enumerated() {
            guard let result = await receipt.observation() else {
                throw Problem("Incomplete decision review")
            }
            if case .failure(let error) = result {
                guard let owners else { throw error }
                failures.append("\(owners[index].owner.service): \(error)")
            }
        }
    }

    func resolve() throws -> Bool {
        let decision = try currentDecision()
        guard try next(decision) == nil else { throw Problem("Incomplete decision review") }
        if case .waitingForNetwork = decision { return false }
        return true
    }
}


/// A decision can change the owner of an allocation. Confirming a VM

/// Register the dependency edges up front. Only receipts cross an edge.
/// A slow return blocks the matching disk, not another container.
extension ResourceQueue {
    fileprivate func registerReviews(_ owners: [OwnerReview]) throws -> [ResourceResult<Void>] {
        let keys = owners.flatMap { owner in
            let id = owner.member.identity
            return [Key.allocationReview(id), .diskReview(id), .containerReview(id)]
        }
        guard Set(keys).count == keys.count, keys.allSatisfy({ version(of: $0) == nil }) else {
            throw Problem("Conflicting review owner")
        }

        return try owners.map { owner in
            let member = owner.member
            let allocation = AllocationReview(
                member: member,
                observation: owner.foreground == nil ? nil : owner.snapshot,
                retiring: owner.proof == nil
            )
            let returned = try submit(allocation, as: .allocationReview(member.identity))
            let disk = DiskReview(member: member, queue: self, input: returned)
            let repaired = try submit(disk, as: .diskReview(member.identity))
            let confirmation = ContainerConfirmation(owner: owner, queue: self, input: repaired)
            return try submit(confirmation, as: .containerReview(member.identity))
        }
    }
}


private struct OwnerReview: Sendable {
    let member: Controller
    let transaction: TransactionID?
    let proof: ConfirmedCommit?
    let removing: ContainerID?
    let foreground: ContainerID?
    let snapshot: NetworkSnapshot?
    let intent: Controller.ReconciliationIntent
}

private protocol ReviewStep: ResourceReconciliation where Proposal == UUID, Result == Void {
    var member: Controller { get }
    var finished: Bool { get set }
    func inspect() async throws
}

extension ReviewStep {
    func nextProposal() -> UUID? { finished ? nil : member.identity }

    mutating func apply(_ proposal: UUID) async throws {
        guard !finished, member.identity == proposal else { throw Problem("Review owner changed") }
        try await inspect()
        finished = true
    }

    func resolve() throws {
        guard finished else { throw Problem("Incomplete owner review") }
    }
}


private struct ForegroundObservation: ReviewStep {
    let member: Controller
    let networks: any NetworkService
    var finished = false

    func inspect() async throws {
        if await member.needsNetworkObservation {
            try await member.recoverStoppedNetwork(observed: networks.inspect())
        }
    }
}

private struct AllocationReview: ReviewStep {
    let member: Controller
    let observation: NetworkSnapshot?
    let retiring: Bool
    var finished = false

    func inspect() async throws {
        if let observation, await member.needsNetworkObservation {
            try await member.recoverStoppedNetwork(observed: observation)
        }
        if retiring, let claim = try await member.retiringAllocation() {
            try await claim.deliver(to: member)
        }
    }
}

private struct DiskReview: ReviewStep {
    let member: Controller
    let queue: ResourceQueue
    let input: ResourceResult<Void>
    var finished = false

    func waiting(for proposal: UUID) async -> [ResourceQueue.Version] { await queue.pending([input]) }

    func inspect() async throws {
        try await input.value()
        if let id = await member.containerID { try await DiskResource.reconcile(id, on: member) }
    }
}

private struct ContainerConfirmation: ReviewStep {
    let owner: OwnerReview
    let queue: ResourceQueue
    let input: ResourceResult<Void>
    var member: Controller { owner.member }
    var finished = false

    func waiting(for proposal: UUID) async -> [ResourceQueue.Version] { await queue.pending([input]) }

    func inspect() async throws {
        try await input.value()
        try await member.confirmDecision(
            transaction: owner.transaction,
            confirmation: owner.proof,
            removing: owner.removing,
            foreground: owner.foreground,
            intent: owner.intent
        )
    }
}


extension Daemon {
    func reviewPeerDecision(
        _ journal: any ManagedStorage,
        id: TransactionID,
        inspection: NetworkInspection,
        source: PeerDecisionSource
    ) async throws -> WithdrawalConfirmation? {
        var protected = Set<Owner>()
        for member in await workspaces[journal.project]?.targets([]) ?? [] where await member.hasNetworkGuest
        {
            protected.insert(member.owner)
        }
        guard serving else { throw CancellationError() }
        return try await journal.reviewPeerDecision(
            id,
            source: source,
            inspection: inspection,
            protecting: protected,
            using: runtime.networkService,
            on: launches.resources
        )
    }
}


private struct NetworkDecisionReview: ResourceReconciliation {
    let inspection: NetworkInspection
    let driver: NetworkReviewDriver
    let protected: Set<Owner>
    let decision: RecoveryPlanner.ProjectDecision
    private(set) var receipt: Reconciler.NetworkConfirmation?
    private(set) var finished = false

    func nextProposal() -> String? { finished ? nil : driver.project }

    mutating func apply(_ project: String) async throws {
        guard nextProposal() == project else { throw Problem("Network review changed") }
        receipt = try await driver.resolve(
            decision,
            inspection: inspection,
            protecting: protected
        )
        finished = true
    }

    func resolve() throws -> Reconciler.NetworkConfirmation? {
        guard finished else { throw Problem("Incomplete network review") }
        return receipt
    }
}


private struct PublicationReview: ResourceReconciliation {
    let proof: ConfirmedCommit
    let members: [Controller]
    let networks: any NetworkService
    private(set) var finished = false

    func nextProposal() -> TransactionID? { finished ? nil : proof.id }

    mutating func apply(_ id: TransactionID) async throws {
        guard nextProposal() == id else { throw UnknownDecision(transaction: id) }
        try await Controller.publishRecovered(proof, among: members, networks: networks)
        finished = true
    }

    func resolve() throws {
        guard finished else { throw UnknownDecision(transaction: proof.id) }
    }
}
