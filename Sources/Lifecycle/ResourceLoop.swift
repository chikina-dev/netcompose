import Domain
import Foundation
import Synchronization

package enum LaunchResource: Hashable, Sendable { case allocation, disk, container }

/// A short physical action is scheduled by its resource identity. A repeated
/// notification observes the same result. The adapter owns the only effect.
struct ResourceAction<Value: Sendable>: ResourceReconciliation {
    let key: ResourceQueue.Key
    private let perform: @Sendable () async throws -> Value
    private var result: Value?

    init(_ key: ResourceQueue.Key, perform: @escaping @Sendable () async throws -> Value) {
        self.key = key
        self.perform = perform
    }

    func nextProposal() -> ResourceQueue.Key? { result == nil ? key : nil }

    mutating func apply(_ proposal: ResourceQueue.Key) async throws {
        guard nextProposal() == proposal else { throw Problem("Stale resource action") }
        try Task.checkCancellation()
        result = try await perform()
    }

    func resolve() throws -> Value {
        guard let result else { throw Problem("Missing resource observation") }
        return result
    }

    func run(on queue: ResourceQueue) async throws -> Value {
        try await converge(on: queue, as: key)
    }
}


package final class CancellationFence: Sendable {
    package init() {}
    private struct State {
        var revoked = false
        var children = [CancellationFence]()
        var task: Task<Void, Never>?
    }
    private let state = Mutex(State())
    package func bind(_ task: Task<Void, Never>) {
        if state.withLock({ value in
            value.task = task
            return value.revoked
        }) {
            task.cancel()
        }
    }
    package func child() -> CancellationFence {
        let child = CancellationFence()
        let revoked = state.withLock { value in
            value.children.append(child)
            return value.revoked
        }
        if revoked { child.revoke() }
        return child
    }

    package func revoke() {
        let (task, children) = state.withLock { value in
            value.revoked = true
            return (value.task, value.children)
        }
        task?.cancel()
        for child in children { child.revoke() }
    }
}


/// A delivery names a single resource. A successful delivery invalidates
/// all proposals derived from the previous observation.
package protocol ResourceReconciliation: Sendable {
    associatedtype Proposal: Sendable
    associatedtype Result: Sendable

    var cancellable: Bool { get }
    func waiting(for proposal: Proposal) async throws -> [ResourceQueue.Version]
    func nextProposal() async throws -> Proposal?
    mutating func apply(_ proposal: Proposal) async throws
    func resolve() async throws -> Result
}

extension ResourceReconciliation {
    package var cancellable: Bool { true }
    package func waiting(for proposal: Proposal) async throws -> [ResourceQueue.Version] { [] }

    package func converge(
        on queue: ResourceQueue = ResourceQueue(),
        as key: ResourceQueue.Key = .scan(UUID())
    ) async throws -> Result {
        let result = try await queue.submit(self, as: key)
        return try await withTaskCancellationHandler {
            try await result.value()
        } onCancel: {
            result.fence.revoke()
        }
    }
}


protocol SharedReconciliation: ResourceReconciliation {
    associatedtype Input: Sendable, Equatable
    var input: Input { get }
}

/// Captured before admission. A fresh mutation slot can serialize work,
/// but cannot select another command, action or set of live dependencies.
struct CandidateLaunch: Sendable {
    let controller: UUID
    let action: Action
    let command: (any CommandAuthority)?
    let dependencies: [String: DependencySource]

    init(_ work: Work) {
        controller = work.controller.identity
        action = work.change.action
        command = work.command
        dependencies = work.dependencies
    }
}


/// Each queue delivery issues a new capability. Closing it is serialized
/// with the conditional write, including the commit acknowledgement.
package final class CandidateWriter: Sendable {
    package let key: ResourceKey
    private let generation: UUID?
    private let active = Mutex(true)

    private let assignment: CandidateAssignment?
    private let launch: CandidateLaunch?

    init(
        _ key: ResourceKey,
        generation: UUID?,
        launch: CandidateLaunch? = nil,
        assignment: CandidateAssignment? = nil
    ) {
        self.assignment = assignment
        self.launch = launch
        self.key = key
        self.generation = generation
    }

    func launch(for controller: Controller) throws -> CandidateLaunch {
        try withRegistration {
            guard let launch, launch.controller == controller.identity else {
                throw Problem("Missing admitted launch")
            }
            return launch
        }
    }

    var hasAssignment: Bool { generation != nil }

    func reservePreparation(for id: TransactionID, _ reserve: () throws -> Void) throws {
        guard key == .network(id), let assignment, let lifetime = assignment.lifetime else {
            throw Problem("Missing network delivery owner")
        }
        try withRegistration {
            try Task.checkCancellation()
            try lifetime.check()
            if let command = assignment.command {
                try command.check()
                try command.commit(reserve)
            } else {
                try reserve()
            }
        }
    }

    func decisionAuthority(
        for candidate: CandidateSnapshot,
        controllers: [Controller]
    ) throws -> (any CommandAuthority)? {
        guard key == .project(candidate.request.id), belongs(to: candidate.intent),
            let assignment, assignment.command?.submission?.id == candidate.intent.operation,
            controllers.allSatisfy({ assignment.controllers[$0.owner] == $0.identity })
        else { throw Problem("Unregistered project decision") }
        return assignment.command
    }

    package func belongs(to intent: ProjectIntent) -> Bool {
        generation == intent.deliveryOwner
    }

    package func withRegistration<T>(_ body: () throws -> T) throws -> T {
        try active.withLock { open in
            guard open else { throw Problem("Expired candidate writer") }
            return try body()
        }
    }

    fileprivate func close() { active.withLock { $0 = false } }
}

/// Created with the original admission. Only its identifier is persisted.
/// Reading an intent or knowing the queue cannot reconstruct a delivery.
package struct CandidateAssignment: Sendable {
    let id = UUID()
    let queue: UUID

    fileprivate let lifetime: LaunchScope?
    fileprivate let command: (any CommandAuthority)?
    fileprivate let controllers: [Owner: UUID]
    private let launches: [Owner: CandidateLaunch]

    package init(queue: ResourceQueue, work: [Work]) throws {
        self.queue = queue.generation
        lifetime = work.first?.controller.launches
        command = work.first?.command
        var identities = [Owner: UUID]()
        for item in work {
            guard identities.updateValue(item.controller.identity, forKey: item.controller.owner) == nil,
                item.controller.owner == item.change.owner,
                item.command?.submission?.id == command?.submission?.id
            else { throw Problem("Conflicting candidate identity") }
        }
        controllers = identities
        var launches = [Owner: CandidateLaunch]()
        for item in work where item.change.steps.contains(.start) {
            let owner = item.change.owner
            guard item.controller.owner == owner, launches[owner] == nil else {
                throw Problem("Conflicting launch assignment")
            }
            launches[owner] = CandidateLaunch(item)
        }
        self.launches = launches
    }

    func includes(_ participant: Participant) -> Bool {
        controllers[participant.change.owner] == participant.controller.identity
            && participant.controller.owner == participant.change.owner
    }

    package func journal(for transaction: TransactionID, on anchor: Controller) throws -> any ProjectJournal {
        guard controllers[anchor.owner] == anchor.identity else {
            throw Problem("Foreign project controller")
        }
        return AssignedJournal(transaction, assignment: id, storage: anchor.journal)
    }

    package func delivery(
        for transaction: TransactionID,
        in journal: any ProjectJournal
    ) throws -> CandidateDeliveryPermit {
        let snapshot = try journal.candidate(transaction)
        guard snapshot.intent.deliveryOwner == id else { throw Problem("Foreign candidate assignment") }
        var members = [CandidateMember: CandidateLaunch]()
        for (name, member) in snapshot.intent.members where member.demand.starts {
            let owner = Owner(project: snapshot.request.project, service: name)
            guard let launch = launches[owner], let target = snapshot.status.members[name]?.target,
                launch.action == snapshot.intent.action,
                launch.command?.submission?.id == snapshot.intent.operation
            else { throw Problem("Launch assignment changed") }
            members[target] = launch
        }
        return CandidateDeliveryPermit(assignment: self, transaction: snapshot.request.id, launches: members)
    }
}

package struct CandidateDeliveryPermit: Sendable {
    let assignment: CandidateAssignment
    let transaction: TransactionID

    let launches: [CandidateMember: CandidateLaunch]

    fileprivate func writer(for key: ResourceKey) -> CandidateWriter {
        let launch: CandidateLaunch?
        switch key {
        case .allocation(_, let member), .container(_, let member): launch = launches[member]
        case .network, .disk, .project: launch = nil
        }
        return CandidateWriter(key, generation: assignment.id, launch: launch, assignment: assignment)
    }

    fileprivate func permits(_ key: ResourceKey) -> Bool {
        switch key {
        case .network(let id), .container(let id, _), .allocation(let id, _), .disk(let id, _),
            .project(let id):
            id == transaction
        }
    }
}

package protocol CandidateWork: ResourceReconciliation {
    mutating func register(_ writer: CandidateWriter)
}

package actor ResourceQueue {
    nonisolated let generation = UUID()
    private var writers = [Key: CandidateWriter]()

    package func submitCandidates<Scope: CandidateWork>(
        _ entries: [(ResourceKey, Scope)],
        using permit: CandidateDeliveryPermit,
        cancellation: CancellationFence
    ) throws -> [ResourceResult<Scope.Result>] {
        guard permit.assignment.queue == generation, entries.allSatisfy({ permit.permits($0.0) }),
            !entries.isEmpty, Set(entries.map { $0.0 }).count == entries.count,
            entries.allSatisfy({ owners[.candidate($0.0)] == nil })
        else { throw Problem("Conflicting candidate group") }

        return try entries.map { key, input in
            let writer = permit.writer(for: key)
            var scope = input
            scope.register(writer)
            writers[.candidate(key)] = writer
            return try submit(scope, as: .candidate(key), cancellation: cancellation.child())
        }
    }

    package enum Key: Hashable, Sendable {
        case project(TransactionID)
        case candidate(ResourceKey)
        case projectSettlement(UUID)
        case decision(TransactionID)
        case networkDecision(TransactionID)
        case definition(String)
        case deferredAllocation(ContainerID, UUID)
        case projectReview(ProjectID)
        case networkReview(String, ProjectID?)
        case publicationReview(TransactionID)
        case restoration(ContainerID, UUID)
        case networkSession
        case projectInventory(String, ProjectID?)
        case containerReview(UUID)
        case diskReview(UUID)
        case allocationReview(UUID)
        case attachment(Owner, UUID)
        case networkRelease(SubnetRelease)
        case retirement(RetiredDiskKey)
        case transfer(ContainerID)
        case stop(TransactionID, UUID)
        case stopVM(TransactionID, UUID)
        case allocationDeadline(ContainerID, UUID)
        case policy(ContainerID, UUID)
        case replacement(TransactionID, ContainerID, UUID)
        case launchInput(ContainerID, UUID, LaunchResource)
        case settlement(TransactionID, UUID)
        case shutdown(UUID)
        case scan(UUID)
    }

    private var owners = [Key: any ResourceDelivery]()
    private var running = Set<Key>()
    private var dirty = Set<Key>()
    private var revisions = [Key: UInt64]()
    package struct Version: Sendable {
        fileprivate let key: Key
        fileprivate let owner: UUID
        fileprivate let revision: UInt64
        package var awaitingFirstObservation: Bool { revision == 0 }
    }

    private var dependencies = [Key: Set<Key>]()
    private var watchers = [Key: Set<Key>]()

    package init() {}

    package func submit<Scope: ResourceReconciliation>(
        _ scope: Scope,
        as key: Key,
        cancellation: CancellationFence = CancellationFence(),
        notice: ResourceNotice? = nil
    ) throws -> ResourceResult<Scope.Result> {
        guard owners[key] == nil else { throw Problem("Duplicate reconciliation: \(key)") }
        let owner = Delivery(scope, key: key, cancellation: cancellation, notice: notice)
        owners[key] = owner
        revisions[key] = 0
        request(key)
        return owner.result
    }

    /// Equal reads of a single declaration share one external application.
    /// Each caller retains its own admission deadline and cancellation.
    func share<Scope: SharedReconciliation>(
        _ scope: Scope,
        as key: Key
    ) throws -> ResourceResult<Scope.Result> {
        if let owner = owners[key] {
            guard let current = owner as? Delivery<Scope>,
                let input = current.sharedInput as? Scope.Input, input == scope.input
            else { throw Problem("Conflicting resource observation: \(key)") }
            return current.result
        }
        let delivery = Delivery(
            scope,
            key: key,
            cancellation: CancellationFence(),
            notice: nil,
            sharedInput: scope.input
        )
        owners[key] = delivery
        revisions[key] = 0
        request(key)
        return delivery.result
    }

    package func submitGroup<Scope: ResourceReconciliation>(
        _ entries: [(Key, Scope)],
        cancellation: CancellationFence,
        notice: ResourceNotice?
    ) throws -> [ResourceResult<Scope.Result>] {
        guard !entries.isEmpty, Set(entries.map { $0.0 }).count == entries.count,
            entries.allSatisfy({ owners[$0.0] == nil })
        else { throw Problem("Conflicting resource group") }
        return try entries.map { key, scope in
            try submit(scope, as: key, cancellation: cancellation.child(), notice: notice)
        }
    }

    /// The parent can suspend between submissions and observations. Its
    /// cancellation still reaches each registered delivery during that gap.
    package func childCancellation(of key: Key) throws -> CancellationFence {
        guard let owner = owners[key] else { throw Problem("Missing reconciliation owner") }
        return owner.cancellation.child()
    }

    /// A subscription is conditional on the revision read before the store.
    /// A dropped notification can delay a read, never satisfy a condition.
    package func versions(of keys: [ResourceKey]) -> [ResourceKey: Version] {
        var result = [ResourceKey: Version]()
        for key in keys { result[key] = version(of: .candidate(key)) }
        return result
    }

    package func version(of key: Key) -> Version? {
        guard let owner = owners[key] else { return nil }
        return revisions[key].map { Version(key: key, owner: owner.identity, revision: $0) }
    }

    /// A key can be reused. Waiting on an earlier delivery never subscribes
    /// to the next holder of the same key.
    package func pending<T>(_ results: [ResourceResult<T>]) -> [Version] {
        results.compactMap { result in
            guard let current = version(of: result.key), current.owner == result.identity else { return nil }
            return current
        }
    }

    private func suspend(_ key: Key, untilChanged inputs: [Version]) {
        guard inputs.allSatisfy({ owners[$0.key]?.identity == $0.owner && revisions[$0.key] == $0.revision })
        else {
            request(key)
            return
        }
        let required = Set(inputs.map(\.key))
        dependencies[key] = required
        for source in required { watchers[source, default: []].insert(key) }
    }

    private func notify(_ key: Key) {
        if let version = revisions[key] { revisions[key] = version &+ 1 }
        if let waiting = watchers.removeValue(forKey: key) {
            for target in waiting { request(target) }
        }
    }

    package func request(_ key: Key) {
        guard owners[key] != nil else { return }
        guard running.insert(key).inserted else {
            dirty.insert(key)
            return
        }
        if let prior = dependencies.removeValue(forKey: key) {
            for source in prior {
                watchers[source]?.remove(key)
                if watchers[source]?.isEmpty == true { watchers[source] = nil }
            }
        }
        Task { await deliver(key) }
    }

    package func rescan() {
        for key in owners.keys { request(key) }
    }

    private func deliver(_ key: Key) async {
        guard let owner = owners[key] else { return }
        let progress = await owner.advance()
        running.remove(key)
        let changed = dirty.remove(key) != nil
        if case .waiting(let inputs) = progress {
            if changed { request(key) } else { suspend(key, untilChanged: inputs) }
            return
        }
        if case .complete(let receipt) = progress {
            // No suspension between releasing a key and making its receipt
            // visible. In particular a rescan must never see both absent.
            writers.removeValue(forKey: key)?.close()
            revisions[key] = nil
            owners[key] = nil
            receipt.publish()
            notify(key)
        } else {
            notify(key)
            // Always sample again after a write, including changes notified
            // while the previous observation was being applied.
            request(key)
        }
    }
}

private enum DeliveryProgress: Sendable {
    case changed
    case waiting([ResourceQueue.Version])
    case complete(any DeliveryReceipt)
}

private protocol DeliveryReceipt: Sendable {
    func publish()
}

private struct Completion<Value: Sendable>: DeliveryReceipt {
    let destination: ResourceResult<Value>
    let outcome: Result<Value, Error>

    func publish() { destination.complete(outcome) }
}

private protocol ResourceDelivery: Actor {
    nonisolated var identity: UUID { get }
    nonisolated var cancellation: CancellationFence { get }
    func advance() async -> DeliveryProgress
}

private actor Delivery<Scope: ResourceReconciliation>: ResourceDelivery {
    nonisolated var identity: UUID { result.identity }
    nonisolated var cancellation: CancellationFence { result.fence }
    nonisolated let result: ResourceResult<Scope.Result>
    nonisolated let sharedInput: (any Sendable)?
    private var progress = DeliveryProgress.changed
    private var scope: Scope
    private var terminal: Result<Scope.Result, Error>?

    init(
        _ scope: Scope,
        key: ResourceQueue.Key,
        cancellation: CancellationFence,
        notice: ResourceNotice?,
        sharedInput: (any Sendable)? = nil
    ) {
        self.sharedInput = sharedInput
        self.scope = scope
        result = ResourceResult(key: key, fence: cancellation, notice: notice)
    }

    func advance() async -> DeliveryProgress {
        let task = Task { await self.execute() }
        if scope.cancellable { result.fence.bind(task) }
        await task.value
        guard let terminal else { return progress }
        return .complete(Completion(destination: result, outcome: terminal))
    }

    private func execute() async {
        do { try await inspect() } catch { terminal = .failure(error) }
    }

    private func inspect() async throws {
        guard let key = try await scope.nextProposal() else {
            terminal = .success(try await scope.resolve())
            return
        }
        let inputs = try await scope.waiting(for: key)
        if !inputs.isEmpty {
            progress = .waiting(inputs)
            return
        }
        progress = .changed
        var current = scope
        try await current.apply(key)
        scope = current
    }
}

package struct ResourceNotice: Sendable {
    fileprivate let key: UUID
    fileprivate let events: AsyncStream<UUID>.Continuation

    package init(_ key: UUID, events: AsyncStream<UUID>.Continuation) {
        self.key = key
        self.events = events
    }
}

package final class ResourceResult<Value: Sendable>: Sendable {
    fileprivate let identity = UUID()
    fileprivate let key: ResourceQueue.Key
    fileprivate let fence: CancellationFence
    private let notice: ResourceNotice?
    private struct State {
        var result: Result<Value, Error>?
        var readers = [CheckedContinuation<Value, Error>]()
    }
    private let state = Mutex(State())

    fileprivate init(key: ResourceQueue.Key, fence: CancellationFence, notice: ResourceNotice?) {
        self.key = key
        self.fence = fence
        self.notice = notice
    }

    package func observation() async -> Result<Value, Error>? {
        state.withLock { $0.result }
    }

    package func value() async throws -> Value {
        try await withCheckedThrowingContinuation { reader in
            let result = state.withLock { state in
                if state.result == nil { state.readers.append(reader) }
                return state.result
            }
            if let result { reader.resume(with: result) }
        }
    }

    fileprivate func complete(_ result: Result<Value, Error>) {
        let readers = state.withLock { state in
            state.result = result
            defer { state.readers.removeAll() }
            return state.readers
        }
        if let notice { notice.events.yield(notice.key) }
        for reader in readers { reader.resume(with: result) }
    }
}
