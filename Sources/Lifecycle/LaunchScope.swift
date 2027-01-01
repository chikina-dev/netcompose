import Domain
import Foundation
import Synchronization

/// A partition grants access only to the assignments it verified. Replacing
/// a configuration file does not by itself widen this set.
package enum ProjectIsolation: Sendable {
    case shared(Problem)
    case services(any RestrictedInventory)

    package var issue: Problem {
        switch self {
        case .shared(let error): error
        case .services(let partition):
            Problem("Unavailable services: " + partition.blocked.sorted().joined(separator: ", "))
        }
    }

    package var permitted: Set<String>? {
        guard case .services(let partition) = self else { return nil }
        return Set(partition.permitted.keys)
    }

    package func verify(_ names: Set<String>, in current: ProjectMembership?) throws {
        guard case .services(let partition) = self, !names.isEmpty,
            names.isSubset(of: partition.permitted.keys)
        else { throw issue }

        guard let current, current.id == partition.projectID,
            names.allSatisfy({ name in
                guard let id = partition.permitted[name] else { return false }
                return current[name] == .assigned(id)
            })
        else { throw Problem("Isolated project changed") }
    }
}


/// The VM reply must still belong to the assignments present at dispatch.
/// This value cannot grant a second dispatch.
struct LaunchAdmission: Sendable {
    fileprivate let owner: Owner
    fileprivate let project: ProjectID
    fileprivate let bindings: [String: ServiceBinding]
}


/// One admission boundary for requests, restoration and delayed restarts.
/// Closing it is synchronous. Resource cleanup is never registered here.
public final class LaunchScope: Sendable {
    package let resources = ResourceQueue()

    private typealias Cancellation = @Sendable () -> Void
    package typealias DeadlineNotice = @Sendable (Owner, ContainerID, ContinuousClock.Instant) -> Void

    private struct Registry {
        var notifyDeadline: DeadlineNotice?
        var isolation = [String: ProjectIsolation]()
        var running = [UUID: Cancellation]()
        var preparing = Set<UUID>()
        var waiters = [CheckedContinuation<Void, Never>]()
    }

    private let registry = Mutex(Registry())

    // A second reader of the same disk must not stand in for the owner
    // of a resident VM. This index has the lifetime of the daemon.
    typealias RemovalHandoff = @Sendable (VMGeneration, TransactionID, StopBlockers) async -> Void

    private struct Resident {
        let attempt: UUID
        let owner: UUID
        let service: String
        let dependencies: [String]
        let project: ProjectPublications
        let acceptRemoval: RemovalHandoff?
        var stopGroup: TransactionID?
    }

    /// Only disks untouched by a local start or stop still belong to the
    /// initial inventory. Drop the set once the last pool is classified.
    private let startup = Mutex<Set<ContainerID>?>([])

    func allowsColdStart(_ id: ContainerID) -> Bool {
        startup.withLock { $0?.contains(id) == false }
    }

    @_spi(DaemonHost) public func finishStartup() {
        startup.withLock { $0 = nil }
    }

    private let residents = Mutex([ContainerID: Resident]())
    private let detaching = Mutex(Set<ContainerID>())

    /// A cold observation cannot race a new registration of the same disk.
    /// Keep the reservation, never a mutex, across the peer response.
    func whileAbsent<T: Sendable>(
        _ disk: ContainerID,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try detaching.withLock { active in
            try requireAbsent(disk)
            guard active.insert(disk).inserted else { throw StopSuperseded() }
        }
        defer { _ = detaching.withLock { $0.remove(disk) } }
        return try await body()
    }

    func register(
        _ generation: VMGeneration,
        for owner: UUID,
        service: String,
        dependencies: [String],
        project: ProjectPublications,
        acceptRemoval: RemovalHandoff? = nil
    ) throws {
        _ = startup.withLock { $0?.insert(generation.container) }
        let entry = Resident(
            attempt: generation.attempt,
            owner: owner,
            service: service,
            dependencies: dependencies,
            project: project,
            acceptRemoval: acceptRemoval
        )
        try detaching.withLock { active in
            guard !active.contains(generation.container) else { throw Problem("Attachment recovery pending") }
            try residents.withLock { current in
                guard current[generation.container] == nil else { throw Problem("VM already registered") }
                current[generation.container] = entry
            }
        }
    }

    /// The store determines membership. Resolve those IDs against the
    /// runtime's own registrations, including owners not yet scheduled.
    func closeAccess(to members: Set<ContainerID>, group: TransactionID) {
        startup.withLock { $0?.formUnion(members) }
        residents.withLock { current in
            for disk in members { current[disk]?.stopGroup = group }
            let selected = members.compactMap { id -> (ProjectPublications, VMGeneration)? in
                guard let resident = current[id] else { return nil }
                return (resident.project, VMGeneration(container: id, attempt: resident.attempt))
            }
            for group in Dictionary(grouping: selected, by: { ObjectIdentifier($0.0) }).values {
                group.first?.0.stop(group.map(\.1))
            }
        }
    }

    func ownsStop(_ group: TransactionID, for generation: VMGeneration) -> Bool {
        residents.withLock { current in
            guard let vm = current[generation.container] else { return false }
            return vm.attempt == generation.attempt && vm.stopGroup == group
        }
    }

    /// A rollback may cancel the other deliveries. Transfer the whole
    /// verified selection before returning the first write failure.
    func handOffRemoval(
        _ group: TransactionID,
        members: Set<ContainerID>,
        waiting: [String: StopBlockers]
    ) async {
        let selected = residents.withLock { current in
            members.compactMap { disk -> (VMGeneration, Resident)? in
                guard let vm = current[disk], vm.stopGroup == group else { return nil }
                return (VMGeneration(container: disk, attempt: vm.attempt), vm)
            }
        }
        for (generation, vm) in selected {
            await vm.acceptRemoval?(generation, group, waiting[vm.service] ?? StopBlockers())
        }
    }

    func contains(_ generation: VMGeneration) -> Bool {
        residents.withLock { $0[generation.container]?.attempt == generation.attempt }
    }

    /// A failed write has no durable membership to read back. Retain
    /// its dependency edges with the original VM attempts instead.
    func stopDependencies(among members: Set<ContainerID>) -> [String: StopBlockers] {
        residents.withLock { current in
            var waiting = [String: StopBlockers]()
            for disk in members {
                guard let vm = current[disk] else { continue }
                let generation = VMGeneration(container: disk, attempt: vm.attempt)
                for service in vm.dependencies {
                    waiting[service, default: StopBlockers()].insert(generation, name: vm.service, in: self)
                }
            }
            return waiting
        }
    }

    func requireStopOrder(for service: String, in members: Set<ContainerID>) throws {
        let waiting = residents.withLock { current in
            members.contains { current[$0]?.dependencies.contains(service) == true }
        }
        if waiting { throw Problem("Waiting for dependent VM to stop before \(service)") }
    }

    func retire(_ generation: VMGeneration) {
        residents.withLock { entries in
            if entries[generation.container]?.attempt == generation.attempt {
                entries[generation.container] = nil
            }
        }
    }

    func resident(_ disk: ContainerID, ownedBy controller: UUID) throws -> VMGeneration? {
        guard let entry = residents.withLock({ $0[disk] }) else { return nil }
        guard entry.owner == controller else { throw StopSuperseded() }
        return VMGeneration(container: disk, attempt: entry.attempt)
    }

    func requireAbsent(_ disk: ContainerID) throws {
        guard residents.withLock({ $0[disk] == nil }) else { throw StopSuperseded() }
    }

    // Access checks also run inside a dispatch's registry lock.
    private let closed = Atomic(false)

    func registerPolicy(_ exit: UUID) -> Bool {
        registry.withLock { !isClosed && $0.preparing.insert(exit).inserted }
    }

    func finishPolicy(_ exit: UUID) {
        registry.withLock { _ = $0.preparing.remove(exit) }
    }

    func ownsPolicy(_ exit: UUID) -> Bool {
        registry.withLock { $0.preparing.contains(exit) }
    }

    // All restoration candidates in one daemon share this policy reason.
    let generation = UUID()
    package let declarations = DeclarationEvents()

    init() {}

    /// Orchestration receives the running daemon's scope. Only the host
    /// creates a new one after acquiring the home listener.
    @_spi(DaemonHost) public static func forDaemon() -> LaunchScope { LaunchScope() }

    /// All launch origins pass here after their last suspension. A stop or
    /// quarantine that wins this decision prevents spending the retry budget.
    @discardableResult
    func admit(
        _ record: Record,
        for owner: Owner,
        in membership: ProjectMembership?,
        creating transaction: TransactionID?,
        command: (any CommandAuthority)?,
        reserving: () throws -> Void
    ) throws -> LaunchAdmission {
        try Task.checkCancellation()
        guard let membership, record.service == owner.service else {
            throw Problem("Missing launch owner: \(owner.service)")
        }
        let expected: ServiceBinding
        if record.pendingCreation == true {
            guard let transaction else { throw Problem("Missing creation reservation") }
            expected = .reserved(transaction, record.id)
        } else {
            expected = .assigned(record.id)
        }
        guard membership[owner.service] == expected else {
            throw Problem("Launch owner changed: \(owner.service)")
        }

        for dependency in record.boot.spec.dependsOn {
            switch membership[dependency] {
            case .assigned: continue
            case .reserved(let operation, _) where operation == transaction: continue
            default: throw Problem("Launch dependency changed: \(dependency)")
            }
        }

        let names = Set(record.boot.spec.dependsOn).union([owner.service])
        try registry.withLock { entries in
            guard !isClosed else { throw CancellationError() }
            try entries.isolation[owner.project]?.verify(names, in: membership)
            // Keep the admission decision and its conditional SQLite write
            // ordered with shutdown, quarantine and intervening stop requests.
            if let command {
                try command.dispatch(owner, in: membership, reserving: reserving)
            } else {
                try reserving()
            }
        }
        return LaunchAdmission(
            owner: owner,
            project: membership.id,
            bindings: Dictionary(uniqueKeysWithValues: names.map { ($0, membership[$0]) })
        )
    }

    func validateReply(
        _ admission: LaunchAdmission,
        for owner: Owner,
        in membership: ProjectMembership?,
        command: (any CommandAuthority)? = nil
    ) throws {
        guard owner == admission.owner else { throw Problem("Launch owner changed") }
        try validate(admission, bindings: admission.bindings, in: membership, command: command)
    }

    /// Retired output belongs to the disk that produced it. A live guest
    /// still requires every assignment that authorized its launch.
    func validateIndependentPublication(
        _ evidence: ActivationEvidence,
        admission: LaunchAdmission,
        in membership: ProjectMembership?,
        command: (any CommandAuthority)? = nil
    ) throws {
        let owner = evidence.owner
        guard admission.owner == owner else { throw Problem("Publication owner changed") }
        switch evidence.state {
        case .running:
            try validateReply(admission, for: owner, in: membership, command: command)
        case .exited, .stopped:
            let expected = ServiceBinding.assigned(evidence.generation.container)
            guard admission.bindings[owner.service] == expected else {
                throw Problem("Retired disk changed")
            }
            try validate(admission, bindings: [owner.service: expected], in: membership, command: command)
        }
    }

    private func validate(
        _ admission: LaunchAdmission,
        bindings: [String: ServiceBinding],
        in membership: ProjectMembership?,
        command: (any CommandAuthority)?
    ) throws {
        try Task.checkCancellation()
        let owner = admission.owner
        guard let membership, membership.id == admission.project,
            bindings.allSatisfy({ membership[$0.key] == $0.value })
        else { throw Problem("Launch assignments changed: \(owner.service)") }

        try registry.withLock { entries in
            guard !isClosed else { throw CancellationError() }
            try entries.isolation[owner.project]?.verify(Set(bindings.keys), in: membership)
            try command?.validateReply(owner)
        }
    }

    /// Order observed dependency exits with reservation and first dispatch.
    func observeExit(_ write: () -> Void) {
        registry.withLock { _ in write() }
    }

    /// A daemon normally shares a single scope. Standalone controllers
    /// may each own one. Acquire each distinct scope once, in stable order.
    static func withStableExecutions(_ scopes: [LaunchScope], _ commit: () throws -> Void) throws {
        let ordered = Dictionary(grouping: scopes, by: ObjectIdentifier.init)
            .sorted { $0.key < $1.key }.compactMap { $0.value.first }

        func acquire(_ rest: ArraySlice<LaunchScope>) throws {
            guard let scope = rest.first else { return try commit() }
            try scope.registry.withLock { registry in
                guard !scope.isClosed else { throw CancellationError() }
                try acquire(rest.dropFirst())
            }
        }
        try acquire(ordered[...])
    }

    /// The reservation and the driver handoff are two distinct linearization
    /// points. A revoke between them must win without calling the VM factory.
    func beginDelivery(
        _ claim: LaunchClaim,
        command: (any CommandAuthority)?,
        store: any LaunchStore
    ) throws {
        try registry.withLock { entries in
            try Task.checkCancellation()
            guard !isClosed else { throw CancellationError() }
            let names = Set(claim.record.boot.spec.dependsOn).union([claim.owner.service])
            try entries.isolation[claim.owner.project]?.verify(names, in: claim.membership)
            func authorize() throws {
                try claim.checkDelivery(in: claim.membership)
                try claim.withRegistration { try store.beginDelivery(claim) }
            }
            if let command {
                try command.beginDelivery(claim.owner, authorizing: authorize)
            } else {
                try authorize()
            }
        }
    }

    func notifyDeadline(_ owner: Owner, id: ContainerID, at deadline: ContinuousClock.Instant) {
        let notify = registry.withLock { entries in isClosed ? nil : entries.notifyDeadline }
        notify?(owner, id, deadline)
    }

    public var isClosed: Bool { closed.load(ordering: .acquiring) }

    @discardableResult
    package func close() -> ClosedAdmission {
        let pending = registry.withLock { entries -> [Cancellation] in
            guard !isClosed else { return [] }
            closed.store(true, ordering: .releasing)
            return Array(entries.running.values)
        }
        for cancel in pending { cancel() }
        return ClosedAdmission(self)
    }

    fileprivate func waitForCompletion() async {
        await withCheckedContinuation { continuation in
            let idle = registry.withLock { entries in
                guard !entries.running.isEmpty else { return true }
                entries.waiters.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }

    private func finish(_ id: UUID) {
        let waiting = registry.withLock { entries -> [CheckedContinuation<Void, Never>] in
            entries.running[id] = nil
            guard entries.running.isEmpty else { return [] }
            defer { entries.waiters.removeAll() }
            return entries.waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    package func check() throws {
        try Task.checkCancellation()
        if isClosed { throw CancellationError() }
    }

    package func run<Value: Sendable>(
        _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let id = UUID()
        let task = try registry.withLock { entries in
            guard !isClosed else { throw CancellationError() }
            let task = Task {
                try check()
                return try await body()
            }
            entries.running[id] = { task.cancel() }
            return task
        }
        defer { finish(id) }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}


@_spi(Orchestration) extension LaunchScope {
    package var isolation: [String: ProjectIsolation] {
        get { registry.withLock { $0.isolation } }
        set { registry.withLock { $0.isolation = newValue } }
    }

    package func routeContainerDeadlines(_ notify: @escaping DeadlineNotice) {
        registry.withLock { $0.notifyDeadline = notify }
    }

}


package struct ClosedAdmission: ~Copyable, Sendable {
    private let scope: LaunchScope
    fileprivate init(_ scope: LaunchScope) { self.scope = scope }

    package consuming func drain() async -> DrainedLaunches {
        await scope.waitForCompletion()
        return DrainedLaunches(scope)
    }
}

package struct DrainedLaunches: ~Copyable, Sendable {
    private let scope: LaunchScope
    fileprivate init(_ scope: LaunchScope) { self.scope = scope }

    package consuming func verifyOwner(_ owner: LaunchScope) throws {
        guard scope === owner else { throw CancellationError() }
    }
}
