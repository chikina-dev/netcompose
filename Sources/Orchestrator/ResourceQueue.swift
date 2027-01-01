import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

protocol CandidateOwner: Sendable {
    func reconcile(_ snapshot: CandidateSnapshot, using registration: CandidateWriter) async throws
}

struct NetworkOwner: CandidateOwner {
    let key: ResourceKey
    let prepare: @Sendable (CandidateSnapshot, CandidateWriter) async throws -> NetworkResource.Preparation
    let record: @Sendable (NetworkResource.Preparation, CandidateWriter) throws -> Void

    func reconcile(_ current: CandidateSnapshot, using registration: CandidateWriter) async throws {
        guard key == registration.key, current.enables(key) else {
            throw Problem("Unexpected network writer")
        }
        try record(await prepare(current, registration), registration)
    }
}

extension DecisionInputs: CandidateOwner {}

/// Each queue entry carries only the selected writer and its input. A
/// duplicate wakeup can observe the receipt but cannot repeat the effect.
private struct CandidateDelivery: CandidateWork {
    private(set) var registration: CandidateWriter?
    mutating func register(_ writer: CandidateWriter) { registration = writer }

    enum Work: Sendable {
        case observe(any CandidateOwner)
        case repair(MemberSettlement)
        case settle(MemberBinding<ContainerOwner>, String?)
    }

    enum Repair: Sendable {
        case active(MemberSettlement)
        case finished(String?)

        var nextKey: ResourceKey? {
            if case .active(let progress) = self { return progress.nextKey }
            return nil
        }
    }

    enum Receipt: Sendable {
        case recorded
        case waiting(DiskOwner.Waiting)
        case repairing(Repair)
    }

    let key: ResourceKey
    let snapshot: CandidateSnapshot
    let work: Work
    let imageReader: (any CommandAuthority)?
    private(set) var receipt: Receipt?

    func nextProposal() -> ResourceKey? { receipt == nil ? key : nil }

    mutating func apply(_ proposal: ResourceKey) async throws {
        guard let registration, registration.key == key, nextProposal() == proposal else {
            throw Problem("Stale candidate notification")
        }
        try Task.checkCancellation()
        switch work {
        case .observe(let owner):
            do {
                try await owner.reconcile(snapshot, using: registration)
                receipt = .recorded
                imageReader?.observeImageUse(snapshot)
            } catch let wait as DiskOwner.Waiting {
                guard proposal == .disk(snapshot.request.id, wait.owner) else {
                    throw Problem("Foreign disk wait")
                }
                receipt = .waiting(wait)
            }
        case .repair(var repair):
            let detail: String?
            do {
                guard let result = try await repair.deliver(proposal) else {
                    receipt = .repairing(.active(repair))
                    return
                }
                detail = result.failure
            } catch {
                guard snapshot.intent.action == .restart else { throw error }
                detail = "Restart recovery failed: \(error)"
            }
            receipt = .repairing(.finished(detail))
        case .settle(let member, let detail):
            guard proposal == member.writer else { throw Problem("Foreign settlement writer") }
            try member.settle(detail, in: snapshot, using: registration)
            receipt = .recorded
        }
    }

    func resolve() throws -> Receipt {
        guard let receipt else { throw Problem("Missing resource observation") }
        return receipt
    }
}

/// An owner subscribes to facts, never to a sibling's entire workflow.
/// The queue registers the complete set before the first delivery runs.
private struct ParticipantDelivery: CandidateWork {
    let key: ResourceKey
    let owner: any CandidateOwner
    let queue: ResourceQueue
    let journal: any ProjectJournal
    let transaction: TransactionID
    let group: [ResourceKey]
    let reader: (any CommandAuthority)?
    private(set) var registration: CandidateWriter?
    private(set) var staged = false
    private(set) var diskLimit: ContinuousClock.Instant?

    mutating func register(_ writer: CandidateWriter) { registration = writer }

    enum Proposal: Sendable {
        case ready(ResourceKey)
        case waiting([ResourceQueue.Version])
    }

    func nextProposal() async throws -> Proposal? {
        // Subscribe to the revisions preceding this read. A change between
        // observing the journal and suspending must trigger another read.
        let versions = await queue.versions(of: group)
        let snapshot = try journal.candidate(transaction)
        switch try snapshot.workState(of: key, staged: staged) {
        case .complete: return nil
        case .ready: return .ready(key)
        case .waiting(let keys):
            return .waiting(
                try keys.map { required in
                    guard let version = versions[required] else {
                        throw Problem("Missing producer for \(required)")
                    }
                    return version
                }
            )
        }
    }

    func waiting(for proposal: Proposal) -> [ResourceQueue.Version] {
        if case .waiting(let inputs) = proposal { return inputs }
        return []
    }

    mutating func apply(_ proposal: Proposal) async throws {
        try Task.checkCancellation()
        guard let registration, registration.key == key, case .ready(key) = proposal else {
            throw Problem("Stale participant")
        }
        let current = try journal.candidate(transaction)
        guard case .ready = try current.workState(of: key, staged: staged) else { return }
        do {
            try await owner.reconcile(current, using: registration)
            if current.stagingKeys.contains(key) { staged = true }
            reader?.observeImageUse(try journal.candidate(transaction))
        } catch let wait as DiskOwner.Waiting {
            let now = wait.clock.now
            let limit = diskLimit ?? wait.limit ?? now + .seconds(30)
            guard now < limit else { throw Problem("Disk still in use: \(wait.owner.name)") }
            diskLimit = limit
            try await wait.clock.sleep(until: min(limit, now + .milliseconds(50)), tolerance: nil)
        }
    }

    func resolve() -> CandidateDelivery.Receipt { .recorded }
}

/// Each removal owns its fence and absence receipt. Subscribe to the
/// dependent keys before re-reading so even a lost wakeup is harmless.
private struct RemovalDelivery: CandidateWork {
    private(set) var registration: CandidateWriter?
    mutating func register(_ writer: CandidateWriter) { registration = writer }

    let key: ResourceKey
    let member: MemberBinding<ContainerOwner>
    let queue: ResourceQueue
    let journal: any ProjectJournal
    let transaction: TransactionID

    func nextProposal() throws -> ResourceKey? {
        let current = try journal.candidate(transaction)
        guard let target = key.participant, let status = current.status.members[target.name],
            status.target == target, member.writer == key, current.decision == .open
        else { throw Problem("Removal owner changed") }
        return status.stopped ? nil : key
    }

    func waiting(for proposal: ResourceKey) async throws -> [ResourceQueue.Version] {
        let prior = try journal.candidate(transaction).removalBlockers(for: proposal)
        var versions = [ResourceKey: ResourceQueue.Version]()
        for source in prior {
            versions[source] = await queue.version(of: .candidate(source))
        }
        let current = try journal.candidate(transaction).removalBlockers(for: proposal)
        return try current.map { source in
            guard let version = versions[source] else { throw Problem("Dependent did not stop") }
            return version
        }
    }

    func apply(_ proposal: ResourceKey) async throws {
        guard let registration, key == proposal else { throw Problem("Unexpected removal owner") }
        try await member.reconcile(journal.candidate(transaction), using: registration)
    }

    func resolve() throws -> CandidateDelivery.Receipt {
        guard try nextProposal() == nil else { throw Problem("Unconfirmed removal") }
        return .recorded
    }
}


/// Owners are registered once. The scheduler delivers only identities,
/// and revalidates a queued identity against the current journal.
struct CandidateInventory: Sendable {
    private let transaction: TransactionID
    private let storage: any ProjectJournal
    private let deliveryPermit: CandidateDeliveryPermit
    private let intent: ProjectIntent
    private let owners: [ResourceKey: any CandidateOwner]
    private let participants: [CandidateMember: MemberBinding<ContainerOwner>]
    private let command: (any CommandAuthority)?
    private var repairs = [CandidateMember: CandidateDelivery.Repair]()
    private var notifications: [ResourceKey]
    let queue: ResourceQueue

    struct Pending: Sendable {
        fileprivate let snapshot: CandidateSnapshot
        fileprivate let results: [(ResourceKey, ResourceResult<CandidateDelivery.Receipt>)]

        var keys: [ResourceKey] { results.map { $0.0 } }
    }

    private(set) var pending: Pending?

    private struct Wait: Sendable {
        let clock: any LifecycleClock
        let until: ContinuousClock.Instant
        let limit: ContinuousClock.Instant
    }
    private var timers = [ResourceKey: Wait]()

    init(_ project: ProjectResources) throws {
        let current = try project.snapshot()
        deliveryPermit = try project.authorizeDelivery(current)
        let tx = current.request.id
        guard let anchor = project.targets.first else { throw Problem("No candidate owner") }
        queue = project.peers?.queue ?? anchor.controller.launches.resources
        transaction = tx
        storage = project.storage
        intent = current.intent
        var registrations: [ResourceKey: any CandidateOwner] = [
            .project(tx): DecisionInputs(
                controllers: project.targets.map(\.controller),
                journal: project.storage
            ),
            .network(tx): project.networkOwner,
        ]
        var registered = [CandidateMember: MemberBinding<ContainerOwner>]()
        for target in project.targets {
            let registration = try MemberRegistration(target, in: project, current: current)
            let container = registration.container
            let disk = registration.disk
            let allocation = registration.allocation
            guard registered.updateValue(container, forKey: registration.key) == nil else {
                throw Problem("Duplicate resource owner")
            }
            registrations[container.writer] = container
            registrations[disk.writer] = disk
            registrations[allocation.writer] = allocation
        }
        guard Set(registrations.keys) == Set(current.keys) else {
            let detail = current.progress(registered: Set(registrations.keys)).explanation
            throw Problem("Incomplete resource inventory for \(project.transaction): \(detail)")
        }
        owners = registrations
        command = project.targets.first?.command
        command?.observeImageUse(current)
        participants = registered
        notifications = current.keys
    }

    private func snapshot() throws -> CandidateSnapshot {
        let current = try storage.candidate(transaction)
        guard current.intent == intent else { throw Problem("Candidate was replaced") }
        return current
    }

    func nextProposal() async throws -> ResourceKey? {
        while true {
            let current = try snapshot()
            switch current.decision {
            case .committed: return nil
            case .withdrawing: throw CancellationError()
            case .open: break
            }
            try Task.checkCancellation()
            var wakeup: Wait?
            for key in notifications where current.enables(key) {
                if case .container(_, let member) = key, let repair = repairs[member]?.nextKey {
                    return repair
                }
                guard let wait = timers[key], wait.clock.now < wait.until else { return key }
                if wakeup.map({ $0.until > wait.until }) ?? true { wakeup = wait }
            }
            guard let wakeup else {
                let report = current.progress(
                    registered: Set(owners.keys),
                    deadlines: timers.mapValues(\.until)
                )
                let detail = report.explanation
                throw UnknownDecision(
                    transaction: transaction,
                    diagnostic: detail.isEmpty ? "No eligible owner for \(transaction)" : detail
                )
            }
            // No slot or DB transaction is held while waiting. Another
            // ready owner always takes precedence over a timer.
            try await wakeup.clock.sleep(until: wakeup.until, tolerance: nil)
        }
    }

    func readyKeys() async throws -> [ResourceKey]? {
        guard let key = try await nextProposal() else { return nil }
        if key == .network(transaction) { return try [key] + snapshot().stagingKeys }
        if intent.action == .down, case .container = key { return try snapshot().removalKeys }
        return [key]
    }

    func schedulableKeys() async throws -> [ResourceKey]? {
        guard let ready = try await readyKeys() else { return nil }
        let current = try snapshot()
        let participants = current.participantKeys
        guard !participants.isEmpty else { return ready }
        return current.status.prepared == nil ? [.network(transaction)] + participants : participants
    }

    private func delivery(
        _ key: ResourceKey,
        in current: CandidateSnapshot,
        preparing: Bool
    ) throws -> CandidateDelivery? {
        guard let owner = owners[key] else { return nil }
        let work: CandidateDelivery.Work
        if let target = key.participant, current.status.members[target.name]?.needsSettlement == true {
            guard current.enables(.container(transaction, target)),
                key == (repairs[target]?.nextKey ?? .container(transaction, target))
            else { return nil }
            guard let member = participants[target] else { throw Problem("Lost settlement target") }
            switch repairs[target] {
            case .finished(let detail): work = .settle(member, detail)
            case .active(let progress): work = .repair(progress)
            case nil: work = .repair(try member.repair(in: current))
            }
        } else {
            guard current.enables(key) else { return nil }
            work = .observe(owner)
        }
        return CandidateDelivery(
            key: key,
            snapshot: current,
            work: work,
            imageReader: preparing ? command : nil
        )
    }

    /// Parallel delivery requires disjoint witnesses or separately scoped
    /// observations. The group decision always rereads the entire set.
    mutating func enqueue(_ keys: [ResourceKey], cancellation: CancellationFence) async throws {
        try Task.checkCancellation()
        guard pending == nil, !keys.isEmpty else { throw Problem("Conflicting candidate delivery") }
        let current = try snapshot()
        let parallel = current.participantKeys
        if !parallel.isEmpty,
            keys == (current.status.prepared == nil ? [.network(transaction)] + parallel : parallel)
        {
            let entries = try keys.map { key -> (ResourceKey, ParticipantDelivery) in
                guard let owner = owners[key] else { throw Problem("Unregistered candidate owner") }
                return (
                    key,
                    ParticipantDelivery(
                        key: key,
                        owner: owner,
                        queue: queue,
                        journal: storage,
                        transaction: transaction,
                        group: keys,
                        reader: command
                    )
                )
            }
            let results = try await queue.submitCandidates(
                entries,
                using: deliveryPermit,
                cancellation: cancellation
            )
            pending = Pending(snapshot: current, results: Array(zip(keys, results)))
            return
        }
        if keys.count > 1, keys == current.removalKeys {
            let entries = try keys.map { key -> (ResourceKey, RemovalDelivery) in
                guard let target = key.participant, let owner = participants[target] else {
                    throw Problem("Unregistered removal owner")
                }
                return (
                    key,
                    RemovalDelivery(
                        key: key,
                        member: owner,
                        queue: queue,
                        journal: storage,
                        transaction: transaction
                    )
                )
            }
            let results = try await queue.submitCandidates(
                entries,
                using: deliveryPermit,
                cancellation: cancellation
            )
            pending = Pending(snapshot: current, results: Array(zip(keys, results)))
            return
        }
        let preparing = keys.count > 1
        if preparing {
            guard keys == [.network(transaction)] + current.stagingKeys,
                keys.allSatisfy(current.enables)
            else { throw Problem("Preparation inputs changed") }
        }
        var entries = [(ResourceKey, CandidateDelivery)]()
        for key in keys {
            guard let owner = try delivery(key, in: current, preparing: preparing) else {
                if !preparing { return }
                throw Problem("Missing resource owner")
            }
            entries.append((key, owner))
        }
        let results = try await queue.submitCandidates(
            entries,
            using: deliveryPermit,
            cancellation: cancellation
        )
        pending = Pending(snapshot: current, results: Array(zip(keys, results)))
    }

    func waitingForOwners() async -> [ResourceQueue.Version] {
        guard let pending else { return [] }
        return await queue.pending(pending.results.map { $0.1 })
    }

    /// Removal from the queue precedes receipt publication. If a writer
    /// is still publishing, keep this batch intact for the next read.
    mutating func collect() async throws {
        guard let pending else { throw Problem("Missing candidate delivery") }
        var outcomes = [Result<CandidateDelivery.Receipt, Error>]()
        for (_, result) in pending.results {
            guard let outcome = await result.observation() else { return }
            outcomes.append(outcome)
        }
        self.pending = nil
        let current = pending.snapshot
        if current.intent.action == .down, outcomes.count > 1 {
            let failures = outcomes.compactMap { result -> String? in
                if case .failure(let error) = result { return String(describing: error) }
                return nil
            }
            if failures.count > 1 { throw Problem(failures.joined(separator: ". ")) }
        }
        for ((key, _), outcome) in zip(pending.results, outcomes) {
            switch try outcome.get() {
            case .waiting(let wait):
                let now = wait.clock.now
                let limit = timers[key]?.limit ?? wait.limit ?? now + .seconds(30)
                guard now < limit else { throw Problem("Disk still in use: \(wait.owner.name)") }
                timers[key] = Wait(
                    clock: wait.clock,
                    until: min(limit, now + .milliseconds(50)),
                    limit: limit
                )
                return
            case .repairing(let repair):
                guard let member = key.participant else { throw Problem("Missing settlement target") }
                repairs[member] = repair
            case .recorded:
                timers[key] = nil
                if let member = key.participant { repairs[member] = nil }
            }
        }
        let changed = try snapshot()
        if pending.results.count > 1 {
            guard changed.status.prepared != nil, changed.removalKeys.isEmpty else {
                throw Problem("Missing group receipt")
            }
            notifications = changed.keys
            return
        }
        let key = pending.results[0].0
        if current.stagingKeys.contains(key) { return }
        command?.observeImageUse(changed)
        guard changed.committed || changed.status.revision != current.status.revision || !repairs.isEmpty
        else {
            throw Problem("No observation from \(key)")
        }
        // Preserve ready peers ahead of a just-notified owner. Include the
        // previous bindings so removal cannot strand an old subscriber.
        var seen = Set<ResourceKey>()
        notifications =
            (notifications.filter { $0 != key && current.enables($0) && changed.enables($0) } + changed.keys
            + current.keys)
            .filter { seen.insert($0).inserted }
    }
}
