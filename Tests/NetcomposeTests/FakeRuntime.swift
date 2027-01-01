import AppleRuntime
import Application
import Foundation
import Images
@_spi(NetworkDriver) import NetworkAPI
import Networking
import Session

@testable import Domain
@_spi(DaemonHost) @_spi(Persistence) @_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

// Construct historical reservations only with test access to both modules.
// The application and the recovery workers cannot select these timings.
extension OperationCompletion {
    init(project: String, id: TransactionID, committed: Bool) {
        self = RetryOverride(project: project).operation(id, committed: committed)
    }
}

extension AbortCompletion {
    init(project: String, id: TransactionID) {
        self = RetryOverride(project: project).abort(id)
    }
}

extension ReleaseCompletion {
    init(project: String, release: SubnetRelease) {
        self = RetryOverride(project: project).released(release)
    }
}

extension NetworkDispatch {
    init(automatic: Bool, clock: any LifecycleClock) {
        self.init(RetryOverride(project: automatic ? nil : ""), clock: clock)
    }
}

extension RestorationBudget {
    init(explicit project: String) {
        self.init(RetryOverride(project: project))
    }
}

extension Reconciler {
    @discardableResult
    static func reconcile(
        project: String,
        snapshot: NetworkSnapshot,
        storage: ContainerFiles,
        networks: any NetworkService,
        expectedCommit: TransactionID? = nil,
        automatic: Bool = false,
        clock: any LifecycleClock = ContinuousClock()
    ) async throws -> ConfirmedCommit? {
        guard storage.project == project else { throw Problem("Fixture owner changed") }
        let journal = try ContainerFiles(
            home: storage.home,
            project: project,
            service: storage.service,
            reviewClock: clock
        )
        let driver = journal.networkReview(
            using: networks,
            budget: automatic ? .automatic : RestorationBudget(explicit: project)
        )
        let decision =
            expectedCommit.map {
                RecoveryPlanner.ProjectDecision.commit($0, removing: [:], stopping: [:])
            } ?? .idle
        let receipt = try await driver.resolve(decision, observed: snapshot, protecting: [])
        return try receipt?.confirmed(in: storage)
    }

    static func drainAbort(storage: ContainerFiles, networks: any NetworkService) async throws {
        guard let id = try storage.pendingAbort() else { return }
        try await drainAbort(
            matching: id,
            storage: storage,
            networks: networks,
            budget: RestorationBudget(explicit: storage.project)
        )
    }
}


extension ContainerFiles {
    /// Tests also construct historical project-wide restart journals.
    func begin(
        _ change: NetworkChange,
        deleting: [String: ContainerID],
        declaration: NetworkReservations?,
        restarting: [String: ContainerID],
        localTargets: [String: ContainerID]? = nil,
        participants: Set<String>? = nil
    ) throws -> NetworkChange {
        try register(
            change,
            creating: [],
            deleting: deleting,
            declaration: declaration,
            replacement: restarting.isEmpty ? nil : restartSnapshot(restarting),
            localTargets: localTargets,
            participants: participants
        )
    }

    func pendingOperation() throws -> Persistence.Operation? {
        let operations = try pendingOperations()
        guard operations.count <= 1 else { throw Problem("Multiple operations for \(project)") }
        return operations.first
    }

    func interruptedStops() throws -> Set<ContainerID> {
        guard let stops = try verifiedStops() else { return [] }
        return Set(stops.targets.values)
    }

    func activatedFixture(_ record: Record) throws -> Record {
        guard try load() == record else { throw Problem("Fixture owner changed") }
        try db.update { rows in
            guard var intent = try rows.get(index), !intent.deleting, intent.id == record.id else {
                throw Problem("Missing fixture owner")
            }
            if intent.pendingCreation == true, let project = try rows.get(projectKey) {
                try rows.assign(intent.id, project: project.id, service: service, reservation: nil)
            }
            intent.manuallyStopped = false
            intent.pendingCreation = nil
            try rows.saveManualState(intent, at: index)
        }
        guard let active = try load() else { throw Problem("Missing fixture record") }
        return active
    }
}

private final class FakeSegment: NetworkSegment {
    let subnet: String

    init(_ subnet: String) { self.subnet = subnet }
}


actor FakeRuntime: RuntimeFactory {
    func detach(_ binding: NetworkBinding) async throws {
        try await networkService.perform(.detach(binding))
    }

    private let faults: RecoveryProbe?
    nonisolated let networkService: any NetworkService
    nonisolated let networks = NetworkManager { config in
        if config.name == "busy" { throw Problem("Injected network failure") }

        return FakeSegment(config.subnet ?? "192.168.77.0/24")
    }

    init(networkService: (any NetworkService)? = nil, faults: RecoveryProbe? = nil) {
        self.networkService = networkService ?? networks
        self.faults = faults
    }

    private(set) var launches = 0
    private(set) var launchRequests = 0
    private(set) var launchOwners = [Owner]()
    private(set) var current: FakeGuest?
    private(set) var gates = [LaunchPublication]()
    private(set) var guests = [Owner: FakeGuest]()
    var failLaunch = false
    private var incompleteStop: Bool?
    private(set) var incompleteGuest: FakeGuest?

    private(set) var pausedLaunchWasCancelled = false
    private func observeCancellation() { pausedLaunchWasCancelled = true }

    private var pausedLaunch: CheckedContinuation<Void, Never>?
    private var pauseAt: Int?
    private var pauseService: String?
    private var expectedReady = 0
    private var holdReply = false

    private var pauseReached = AsyncStream<Void>.makeStream()

    func pauseNextLaunch(after count: Int = 0, service: String? = nil) {
        pauseReached = AsyncStream<Void>.makeStream()
        pausedLaunchWasCancelled = false
        pauseAt = launchRequests + count
        expectedReady = launches + count
        pauseService = service
    }

    func pauseNextReply() {
        pauseReached = AsyncStream<Void>.makeStream()
        holdReply = true
    }

    func waitForLaunch() async throws {
        let reached = pauseReached.stream
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in reached {} }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw Problem("Launch never reached the requested boundary")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
    }

    func resumeLaunch() {
        pausedLaunch?.resume()
        pausedLaunch = nil
    }

    func rejectLaunch(_ reject: Bool) { failLaunch = reject }

    func interruptNextLaunch(rejectStop: Bool) {
        incompleteStop = rejectStop
    }


    func resolve(_ spec: Spec) -> BootConfig {
        BootConfig(spec: spec, digest: "test", arguments: spec.command)
    }

    func unpack(_ config: BootConfig, to disk: DiskDestination) async throws -> FileHandle {
        try faults?.observe(.unpack, .before)
        return try await disk.create { [faults] output in
            try output.write(contentsOf: Data("clean".utf8))
            try faults?.observe(.unpack, .after)
        }
    }

    func launch(_ request: consuming GuestLaunch) async -> GuestStartResult {
        do { return try await startGuest(request) } catch { return .absent(error) }
    }

    private func startGuest(_ request: consuming GuestLaunch) async throws -> GuestStartResult {
        let config = request.config
        let storage = request.directory
        let binding = request.binding
        let publication = request.publication
        gates.append(publication)
        launchRequests += 1
        launchOwners.append(binding.lease.owner)
        try faults?.observe(.launch, .before)
        let shouldPause =
            pauseService.map { $0 == binding.lease.owner.service } ?? (pauseAt == launchRequests - 1)
        if shouldPause {
            pauseService = nil
            pauseAt = nil
            await withTaskCancellationHandler {
                await withCheckedContinuation {
                    pausedLaunch = $0
                    if launches >= expectedReady { pauseReached.continuation.finish() }
                }
            } onCancel: {
                Task { await self.observeCancellation() }
            }
        }
        try Task.checkCancellation()
        if failLaunch || config.arguments == ["fail-boot"] { throw Problem("Injected start failure") }

        if !binding.lease.links.isEmpty {
            try await networkService.perform(.attach(binding))
            try await networkService.perform(.activate(binding))
        }
        let directory = try storage.verified()
        launches += 1
        let vm = FakeGuest(disk: directory.appendingPathComponent("rootfs.ext4"), faults: faults) {
            [networkService] in
            if !binding.lease.links.isEmpty { _ = try? await networkService.perform(.detach(binding)) }
        }
        current = vm
        guests[binding.lease.owner] = vm
        if pausedLaunch != nil && launches >= expectedReady { pauseReached.continuation.finish() }
        do { try faults?.observe(.launch, .after) } catch {
            return .retained(IncompleteLaunch(guest: vm, cause: error, cleanup: Problem("Pending shutdown")))
        }
        if let reject = incompleteStop {
            incompleteStop = nil
            incompleteGuest = vm
            await vm.rejectStop(reject)
            return .retained(
                IncompleteLaunch(guest: vm, cause: Problem("Boot failed"), cleanup: Problem("Stop failed"))
            )
        }
        if holdReply {
            holdReply = false
            await withCheckedContinuation {
                pausedLaunch = $0
                pauseReached.continuation.finish()
            }
        }
        return .running(vm)
    }
}


actor FakeGuest: Guest {
    private let faults: RecoveryProbe?
    let disk: URL
    var code: Int32?
    var waiter: CheckedContinuation<Int32, Never>?
    var failStop = false
    private var beforeStop: (@Sendable () async throws -> Void)?
    func observeStop(_ observe: @escaping @Sendable () throws -> Void) { beforeStop = observe }
    func pauseBeforeStop(_ observe: @escaping @Sendable () async throws -> Void) { beforeStop = observe }

    private var detach: (@Sendable () async -> Void)?
    init(disk: URL, faults: RecoveryProbe? = nil, detach: @escaping @Sendable () async -> Void) {
        self.faults = faults
        self.disk = disk
        self.detach = detach
    }

    func loseDetach() { detach = nil }


    func exec(_ arguments: [String]) throws -> Output {
        if arguments.first == "write" { try Data(arguments[1].utf8).write(to: disk) }
        return Output(stdout: try String(contentsOf: disk, encoding: .utf8))
    }

    private(set) var executions = 0
    private var beforeExecution: (@Sendable () async -> Void)?

    func pauseBeforeExecution(_ body: @escaping @Sendable () async -> Void) { beforeExecution = body }

    func execute(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) async throws -> Int32 {
        let prepare = beforeExecution
        beforeExecution = nil
        await prepare?()
        try permit.begin()
        executions += 1
        let result = try exec(arguments)
        if case .attached(let io, _) = mode { try io.write(Data(result.stdout.utf8), false) }

        return result.code
    }


    func rejectStop(_ reject: Bool) { failStop = reject }

    func stop() async throws {
        try Task.checkCancellation()
        try faults?.observe(.stop, .before)
        try await beforeStop?()
        beforeStop = nil
        if failStop { throw Problem("Injected stop failure") }
        exit(0)
        await detach?()
        detach = nil
        try faults?.observe(.stop, .after)
    }

    func exit(_ status: Int32) {
        guard code == nil else { return }
        code = status
        waiter?.resume(returning: status)
        waiter = nil
    }

    func wait() async -> Int32 {
        if let code { return code }
        return await withCheckedContinuation { waiter = $0 }
    }
}


extension ContainerFiles {
    func reserveFixtureDisk() throws -> TransactionID {
        let owner = Owner(project: project, service: service)
        return try begin(
            NetworkChange(project: project, requests: [owner: []]),
            creating: [service],
            deleting: [:],
            declaration: nil
        ).id
    }

    func prepareDisk(_ boot: BootConfig, using unpacker: any DiskUnpacker) async throws -> PreparedDisk {
        let transaction = try reserveFixtureDisk()
        defer { try? simulateCompletion(transaction) }
        return try await prepareDisk(boot, transaction: transaction, using: unpacker)
    }

    func prepare(_ boot: BootConfig, runtime: any DiskUnpacker) async throws -> Record {
        try await prepareDisk(boot, using: runtime).take()
    }
}


func offlineBinding(owner: Owner = Owner(project: "demo", service: "app")) -> NetworkBinding {
    return NetworkBinding(Lease(instance: InstanceID(), owner: owner, links: [], requests: []))
}

extension ContainerRuntime {
    func start(
        _ dispatch: consuming VMDispatch,
        binding: NetworkBinding
    ) async throws -> (RuntimeSession, AsyncStream<RuntimeEvent>) {
        let result = try await launch(
            dispatch,
            directory: LaunchDirectory { FileManager.default.temporaryDirectory },
            binding: binding,
            publication: LaunchPublication(BatchPublication(transaction: TransactionID()))
        )
        switch result {
        case .running(let session, let events): return (session, events)
        case .blocked(_, let error), .absent(_, let error): throw error
        }
    }
}


/// Node fixtures have no daemon. Drive their clock explicitly and require
/// the same admission ticket as a daemon before retrying a guest.
enum FixtureDeadlines {
    typealias Delivery = @Sendable (Controller, RestartTicket) async -> Void

    static func admit(_ member: Controller, ticket: RestartTicket, home: URL) async {
        let store = LocalStorage(home: home)
        let owner = member.owner
        do {
            let target = try ProjectTicket(restarting: owner, in: store)
            let scope = OperationScope(
                id: OperationID(),
                command: CommandPreparation(retrying: owner),
                ticket: target,
                now: member.clock.now
            )
            defer { scope.finish() }
            let permit = try scope.admit(in: store, resources: [.project(owner.project)], clock: member.clock)
            await PolicyLaunch.retry(member, ticket: ticket, command: permit)
        } catch {
            await member.deferNetworkRetry(ticket)
        }
    }

    static func bind(
        _ scope: LaunchScope,
        clock: any LifecycleClock,
        home: URL,
        delivery: Delivery? = nil,
        lookup: @escaping @Sendable (Owner) async -> Controller?
    ) {
        scope.routeContainerDeadlines { [weak scope] owner, id, deadline in
            Task {
                try? await scope?.run {
                    try await clock.sleep(until: deadline, tolerance: nil)
                    guard let member = await lookup(owner),
                        let ticket = await member.reviewDeadlines(for: id)
                    else { return }
                    if let delivery {
                        await delivery(member, ticket)
                    } else {
                        await admit(member, ticket: ticket, home: home)
                    }
                }
            }
        }
    }
}


extension Controller {
    init(
        files: ContainerFiles,
        runtime: any RuntimeFactory,
        launches: LaunchScope = LaunchScope(),
        clock: any LifecycleClock = ContinuousClock(),
        publications: ProjectPublications = ProjectPublications(),
        delivery: FixtureDeadlines.Delivery? = nil
    ) throws {
        try self.init(
            storage: ContainerFiles(
                home: files.home,
                project: files.project,
                service: files.service,
                reviewClock: clock
            ),
            runtime: runtime,
            launches: launches,
            clock: clock,
            publications: publications
        )
        FixtureDeadlines.bind(launches, clock: clock, home: files.home, delivery: delivery) {
            [weak self] owner in
            guard self?.owner == owner else { return nil }
            return self
        }
    }

    func restoreFixture() async throws {
        let attempt = try await planRestoration(afterDaemonRestart: true, interrupted: [], resuming: nil)
        if let attempt {
            try await reconcileRestoration(attempt, interrupted: [])
        } else {
            let release = try await confirmInactiveRestoration(
                afterDaemonRestart: true,
                interrupted: [],
                observed: nil
            )
            try await release?.deliver(to: self)
        }
    }
}


extension Daemon {
    func reconcile(_ event: Reconciliation) async -> Output {
        let selected = event.target(needsNetworkReset: needsNetworkReset).selected
        return await reconcile(event, budget: RestorationBudget(explicit: selected))
    }

    init(
        home: URL,
        runtime: any RuntimeFactory,
        catalog: any ImageService,
        launches: LaunchScope = LaunchScope(),
        builder: (any BuilderLifecycle)? = nil,
        clock: any LifecycleClock = ContinuousClock()
    ) {
        let storage = LocalStorage(home: home, clock: clock)
        let prepared = PreparedHome(storage: storage, projects: [:], inherit: storage.startupDecisions)
        self.init(
            home: prepared,
            imageDelivery: ImageDelivery(home: prepared, catalog: catalog, launches: launches),
            clients: RequestHandling.delivery(),
            interfaces: RequestHandling.interfaces(lookup: HostInterfaces.snapshot),
            runtime: runtime,
            catalog: catalog,
            launches: launches,
            builder: builder,
            clock: clock
        )
    }
}


extension Workspace {
    func reconcile(_ snapshot: NetworkSnapshot?, operations: [any ProjectOperation]) async throws {
        try await reconcile(
            snapshot.map(NetworkInspection.init(proposed:)),
            operations: operations,
            budget: RestorationBudget(explicit: project)
        )
    }

    func releaseSubnets() async throws {
        try await releaseSubnets(budget: RestorationBudget(explicit: project))
    }

    init(
        project: String,
        home: URL,
        runtime: any RuntimeFactory,
        launches: LaunchScope,
        clock: any LifecycleClock = ContinuousClock(),
        delivery: FixtureDeadlines.Delivery? = nil
    ) {
        self.init(
            project: project,
            store: LocalStorage(home: home, clock: clock),
            runtime: ProjectRuntime(runtime, launches: launches),
            launches: launches,
            clock: clock
        )
        FixtureDeadlines.bind(launches, clock: clock, home: home, delivery: delivery) { [weak self] owner in
            guard owner.project == project else { return nil }
            return try? await self?.existing(owner.service)
        }
    }
}


extension NetworkBinding {
    // Interrupted-dispatch fixtures pin an existing attachment generation.
    static func fixture(_ lease: Lease, attempt: UUID) throws -> Self {
        struct Saved: Encodable {
            let lease: Lease
            let id: UUID
        }
        let bytes = try JSONEncoder().encode(Saved(lease: lease, id: attempt))
        return try JSONDecoder().decode(Self.self, from: bytes)
    }
}

private struct RuntimeOnlyStore: LaunchStore {
    func reserveLaunch(_ claim: LaunchClaim) throws -> RestartHistory? { nil }
}


/// Runtime-only fixtures still need an admitted, matching launch.
extension ControllerLifecycle {
    mutating func dispatch(
        _ permit: consuming LaunchPermit<ReadyToLaunch>,
        binding: NetworkBinding
    ) throws -> VMDispatch {
        guard let record = storage.record else { throw Problem("Missing fixture disk") }
        let owner = Owner(project: "demo", service: record.service)
        let tx = TransactionID()
        var membership = ProjectMembership(id: ProjectID(), assigned: [:])
        if record.pendingCreation == true {
            try membership.reserve(record.service, for: tx, id: record.id)
        } else {
            membership = ProjectMembership(id: membership.id, assigned: [record.service: record.id])
        }
        let input = LaunchInput(
            owner: owner,
            record: record,
            reason: .start(tx),
            transaction: tx,
            membership: membership,
            dependencies: LaunchDependencies([], in: membership),
            lease: binding.lease,
            history: RestartHistory(),
            demand: nil,
            stopping: false,
            occupied: false,
            disk: record.id,
            deadline: nil
        )
        let slot = try LaunchScope().reserve(
            input,
            attempt: permit.id,
            clock: ContinuousClock(),
            command: nil,
            store: RuntimeOnlyStore()
        )
        return try dispatch(permit, with: slot)
    }
}


extension ContainerFiles {
    func launchFixture(_ reason: LaunchReason) throws -> LaunchInput {
        guard let record = try load(), let membership = try membership() else {
            throw Problem("Missing fixture")
        }
        let owner = Owner(project: project, service: service)
        let requests = record.boot.spec.networks
        let links = requests.enumerated().map { index, item in
            Link(
                generation: Generation(),
                network: item.network.name,
                guest: "eth\(index)",
                ip: "10.0.0.2",
                mac: "02:00:00:00:00:02",
                gateway: "10.0.0.1",
                prefix: 24
            )
        }
        var lease = Lease(instance: InstanceID(), owner: owner, links: links, requests: requests)
        if !requests.isEmpty {
            lease.registration = NetworkRegistration(
                owner: owner,
                identity: .container(membership.id, record.id),
                requests: requests,
                instance: lease.instance
            )
        }
        let transaction: TransactionID?
        switch reason {
        case .start(let id), .up(let id): transaction = id
        default: transaction = nil
        }
        return LaunchInput(
            owner: owner,
            record: record,
            reason: reason,
            transaction: transaction,
            membership: membership,
            dependencies: LaunchDependencies(record.boot.spec.dependsOn, in: membership),
            lease: lease,
            history: try restartHistory(record.id),
            demand: try restartIntent(record.id),
            stopping: false,
            occupied: false,
            disk: record.id,
            deadline: nil
        )
    }

    @discardableResult
    func recordLaunch(_ id: ContainerID, request: TransactionID, attempt: UUID) throws -> RestartHistory {
        let input = try launchFixture(.requested(request))
        guard input.record.id == id else { throw Problem("Wrong target") }
        let reservation = try LaunchScope().reserve(
            input,
            attempt: attempt,
            clock: ContinuousClock(),
            command: nil,
            store: self
        )
        guard let history = reservation.history else { throw Problem("Missing dispatch") }
        try reservation.delivery.begin(.fixture(input.lease, attempt: attempt))
        return history
    }
}


extension RestorationAuthority {
    mutating func begin(_ target: ContainerID, afterDaemonRestart: Bool) -> RestorationAttempt {
        begin(
            target,
            afterDaemonRestart: afterDaemonRestart,
            revision: 0,
            reason: .policy,
            ports: [],
            dependencies: LaunchDependencies([], in: ProjectMembership(id: ProjectID(), assigned: [:]))
        )
    }
}

extension Controller {
    nonisolated func apply(
        _ action: Action,
        spec: Spec? = nil,
        command: (any CommandAuthority)? = nil
    ) async throws {
        try await ProjectResources.single(self, action: action, spec: spec, command: command)
    }

    nonisolated func reconcileRestoration(
        _ attempt: RestorationAttempt,
        interrupted: Set<ContainerID>
    ) async throws {
        if let candidate = try await ProjectResources.admitRestoration(
            self,
            attempt: attempt,
            interrupted: interrupted
        ) {
            do {
                _ = try await candidate.result()
                await releaseRestoration(attempt)
            } catch {
                await releaseRestoration(attempt)
                throw error
            }
        }
    }
}

extension Controller {
    nonisolated func settleActivation(_ id: TransactionID, committed: Bool) async throws {
        let review = ActivationReview(self, id: id, committed: committed)
        try await review.converge(on: launches.resources, as: .settlement(id, identity))
    }
}

extension ContainerFiles {
    @discardableResult
    func recordStops(
        _ records: [Record],
        including unavailable: VerifiedStops? = nil,
        request: OperationRequest? = nil
    ) throws -> SavedStops {
        try acceptStop(StopSubmission(records, including: unavailable, request: request))
    }

    func recoverLiveStop(_ record: Record, attempt: UUID) throws -> SavedStops {
        try resumeStop(StopRecovery(order: .admitted(TransactionID()), record: record, attempt: attempt))
    }
}
