import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// Project membership is already released. A receipt for one disk
/// cannot prove that a network or even another disk was reclaimed.
struct RemovalReconciliation: ResourceReconciliation {
    enum Proposal: Sendable {
        case retire(RetiredDiskKey)
        case disk(RetiredDiskKey)
        case network
        case observe
    }

    private let decision: CommittedRemoval?
    private let targets: [RetiredDiskKey]
    private let members: [Owner: Participant]
    private let request: NetworkChange
    private let storage: any ProjectJournal
    private let network: any NetworkService

    private var retired = Set<RetiredDiskKey>()
    private var receipts = [RetiredDiskKey: Swift.Result<Void, Error>]()
    private let queue: ResourceQueue
    private var reclamations = [RetiredDiskKey: ResourceResult<Void>]()
    private var commit: ResourceResult<ConfirmedCommit>?
    private var confirmation: Swift.Result<ConfirmedCommit, Error>?

    init(
        _ request: NetworkChange,
        storage: any ProjectJournal,
        network: any NetworkService,
        work: [Participant]
    ) throws {
        guard let queue = work.first?.controller.launches.resources else { throw Problem("Empty removal") }
        self.queue = queue
        var targets = [Owner: ContainerID]()
        var members = [Owner: Participant]()
        for item in work where item.change.steps.contains(.remove) {
            guard let id = item.change.prior?.id, members.updateValue(item, forKey: item.change.owner) == nil
            else { throw Problem("Missing or duplicate removal owner") }
            targets[item.change.owner] = id
        }
        let proof = targets.isEmpty ? nil : try CommittedRemoval(request.id, in: storage)
        decision = proof
        let keys = try proof?.keys(for: targets) ?? []
        let byOwner = Dictionary(uniqueKeysWithValues: keys.map { ($0.owner, $0) })
        self.targets = work.compactMap { byOwner[$0.change.owner] }
        self.members = members
        self.request = request
        self.storage = storage
        self.network = network
    }

    func nextProposal() -> Proposal? {
        if let key = targets.first(where: { !retired.contains($0) }) { return .retire(key) }
        if let key = targets.first(where: { receipts[$0] == nil && reclamations[$0] == nil }) {
            return .disk(key)
        }
        if commit == nil && confirmation == nil { return .network }
        return confirmation == nil || !reclamations.isEmpty ? .observe : nil
    }

    func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        guard case .observe = proposal else { return [] }
        var pending = await queue.pending(Array(reclamations.values))
        if let commit { pending += await queue.pending([commit]) }
        return pending
    }

    mutating func apply(_ proposal: Proposal) async throws {
        switch proposal {
        case .retire(let key):
            guard let decision, let member = members[key.owner] else {
                throw Problem("Missing removal decision")
            }
            try await member.borrow { try await $0.controller.retire(decision, using: $0.permit) }
            retired.insert(key)
        case .disk(let key):
            guard let decision, let member = members[key.owner], retired.contains(key) else {
                throw Problem("Disk still owned")
            }
            let controller = member.controller
            let owner = DiskReclamationOwner(
                key: key,
                disks: controller.disks,
                permit: try .initial(key, decision: decision)
            )
            do {
                reclamations[key] = try await queue.submit(owner, as: .retirement(key))
            } catch { receipts[key] = .failure(error) }
        case .network:
            let owner = CommitObservation(request, storage: storage, networks: network)
            do { commit = try await queue.submit(owner, as: .networkDecision(request.id)) } catch {
                confirmation = .failure(error)
            }
        case .observe:
            for (key, outcome) in reclamations {
                guard let receipt = await outcome.observation() else { return }
                receipts[key] = receipt
                reclamations[key] = nil
            }
            guard let commit, let receipt = await commit.observation() else { return }
            do {
                let confirmed = try receipt.get()
                let decision = try CommittedChange(request, storage: storage)
                try await decision.finish(confirmed, using: network)
                confirmation = .success(confirmed)
            } catch {
                confirmation = .failure(error)
            }
        }
    }

    func resolve() async throws -> [ContainerStatus] {
        var states = [ContainerStatus]()
        var failures = [String]()
        var pending = [RetiredDiskKey]()
        for key in targets {
            guard let member = members[key.owner], let result = receipts[key] else {
                throw Problem("Unverified disk handoff")
            }
            states.append(await member.controller.status)
            if case .failure(let error) = result {
                pending.append(key)
                failures.append("\(key.owner.service): \(error)")
            }
        }
        guard let confirmation else { throw Problem("Unobserved network decision") }
        var outstanding: RecoveryPending
        switch confirmation {
        case .success:
            if failures.isEmpty { return states }
            outstanding = RecoveryPending(transaction: request.id, removalFailures: failures)
        case .failure(let error):
            outstanding = RecoveryPending(transaction: request.id, removalFailures: failures, cause: error)
        }
        outstanding.retired = pending
        outstanding.statuses = states
        outstanding.allRetired = true
        throw outstanding
    }
}
