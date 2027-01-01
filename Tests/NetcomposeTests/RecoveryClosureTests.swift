import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(DaemonHost) @_spi(Persistence) @_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension AbortTrace.Cut {
    fileprivate var statement: String? {
        switch self {
        case .intake: "INSERT ON network_windows"
        case .reservation: "UPDATE ON network_windows"
        case .settlement: "DELETE ON network_windows"
        case .acknowledgement: "DELETE ON records WHEN OLD.namespace='network-acknowledgements'"
        default: nil
        }
    }
}


private actor MeasuredNetwork: NetworkService {
    typealias Cut = AbortTrace.Cut
    let network = FakeRuntime().networks
    private var fault = Cut.healthy
    private(set) var calls = [Cut]()

    private var hostBusy = false
    func holdHost(_ busy: Bool) { hostBusy = busy }
    private var nextAbort: (@Sendable () -> Void)?
    func observeAbort(_ observer: @escaping @Sendable () -> Void) { nextAbort = observer }
    func arm(_ cut: Cut) { fault = cut }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let before: Cut
        let after: Cut
        switch command {
        case .restore(let items) where hostBusy && !items.isEmpty: throw HostUnavailable("waiting")
        case .claimAbort: (before, after) = (.claimBefore, .claimAfter)
        case .abort: (before, after) = (.abortBefore, .abortAfter)
        case .acknowledge: (before, after) = (.ackBefore, .ackAfter)
        default: return try await network.perform(command)
        }
        calls.append(before)
        if before == .abortBefore {
            nextAbort?()
            nextAbort = nil
        }
        if fault == before { throw Problem(before.rawValue) }
        let outcome = try await network.perform(command)
        calls.append(after)
        if fault == after { throw Problem(after.rawValue) }
        return outcome
    }
}


@Suite(.serialized)
struct RecoveryClosureTests {
    @Test(arguments: [false, true], [false, true])
    func fullDownAcceptsOnlyTheRetainedPeerWithdrawal(live: Bool, interrupted: Bool) async throws {
        let rule = "boundary/executed/continuity/peerOnly/\(live)/\(interrupted)"
        let trial = try Evidence.Trial([rule])
        let fixture = RecoveryContractTests()
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let file = try ContainerFiles(home: home, project: "demo", service: "app", reviewClock: clock)
        var change = NetworkChange(
            project: "demo",
            requests: live ? [:] : [fixture.owner: fixture.connected.networks]
        )
        if live {
            let up = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
            try #require(up.code == 0)
            let view = try await peer.perform(.inspect)
            let declaration = try #require(view.declarations["demo"])
            change.desired = declaration
            change.base = declaration.revision
        }
        _ = try await peer.perform(.prepare(change))
        await peer.arm(.abortBefore)
        let key = ReconciliationTarget.transaction("demo", change.id)
        for _ in 0..<8 {
            _ = await daemon.review(key)
            clock.advance(by: .seconds(30))
        }
        try #require(try file.cleanupExhausted(change.id))
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        let status = await daemon.handle(fixture.request(.health))
        try #require(status.stdout.contains("pending operations 1,"), "\(status.stdout)")
        try #require(status.stdout.contains("abort \(change.id)"))
        try #require(status.stdout.contains("run down for the whole project"))
        let down = fixture.request(.project(.down, nil, []))
        await peer.arm(.healthy)
        _ = await daemon.review(key)
        _ = await daemon.handle(fixture.request(.project(.down, nil, ["missing"])))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await daemon.handle(down)
        }
        try #require(await cancelled.value.operationID == nil)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(try await peer.perform(.inspect).transactions[change.id] == "demo")

        let store = LocalStorage(home: home)
        if interrupted {
            await peer.arm(.abortBefore)
            let failed = await daemon.handle(down)
            let attempt = try #require(failed.operationID)
            try #require(failed.code == 1, "\(failed.stderr)")
            try #require(try store.result(attempt)?.code == 1)
            try #require(try file.cleanupExhausted(change.id))
            if live { try #require(try file.load() != nil) }
            await peer.arm(.healthy)
        }

        let events = AsyncStream<UUID>.makeStream()
        let sent = UUID()
        await peer.observeAbort { events.continuation.yield(sent) }
        let done = await daemon.handle(down, registrations: events.continuation)
        events.continuation.finish()
        var ordering = [UUID]()
        for await id in events.stream { ordering.append(id) }
        try #require(done.code == 0, "\(done.stderr)")
        let request = try #require(done.operationID)
        try #require(ordering == [request, sent])
        try #require(try store.result(request)?.code == 0)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == (interrupted ? 6 : 5))
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(try file.pendingAbort() == nil)
        try #require(try file.projectIdentity() == nil)
        try #require(try file.load() == nil)
        try #require(await runtime.launchRequests == (live ? 1 : 0))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func proposedReceiptCannotResolveAPendingPeer(commit: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/proposedReceipt/\(commit)"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app", reviewClock: clock)
        let peer = MeasuredNetwork()
        let initial = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        let id = initial.id
        let decision: RecoveryPlanner.ProjectDecision
        if commit {
            let request = try file.begin(initial, deleting: [:], declaration: nil)
            let prepared = try await peer.perform(.prepare(request))
            try file.decide(id, activating: [], leases: prepared.leases, declaration: nil)
            decision = .commit(id, removing: [:], stopping: [:])
        } else {
            let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
            try await exhaust(initial, in: daemon, peer: peer, clock: clock)
            try await daemon.shutdown()
            try #require(try file.cleanupExhausted(id))
            decision = .abort(id)
        }

        let original = try await peer.perform(.inspect)
        try #require(original.transactions[id] == "demo")
        let driver = file.networkReview(using: peer)
        for fabricate in [false, true] {
            var proposed = original
            proposed.transactions[id] = nil
            if fabricate {
                proposed.receipts[id] = NetworkReceipt(
                    project: "demo",
                    projectID: original.preparations[id]?.project,
                    decision: commit ? .commit : .abort
                )
            }
            _ = try await #require(throws: UnknownDecision.self) {
                try await driver.resolve(decision, observed: proposed, protecting: [])
            }
            try #require(try await peer.perform(.inspect).transactions[id] == "demo")
            if commit {
                try #require(try file.pendingOperation()?.decisionAttempts == nil)
            } else {
                try #require(try file.pendingAbort() == id)
                try #require(try file.cleanupExhausted(id))
            }
        }

        if commit {
            let verified = try await driver.resolve(decision, observed: original, protecting: [])
            try #require(try verified?.confirmed(in: file).id == id)
        } else {
            _ = try await peer.perform(.abort(id))
            _ = try await driver.resolve(decision, observed: peer.perform(.inspect), protecting: [])
            try #require(try file.pendingAbort() == nil)
            try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        }
        try #require(try await peer.perform(.inspect).transactions[id] == nil)
        try trial.finish(.passed)
    }

    @Test func failedReservationDoesNotRearmAnExpiredDeadline() async throws {
        let trial = try Evidence.Trial(["boundary/executed/remoteAbort/expiredReservation"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        _ = try await peer.perform(.prepare(change))
        await peer.arm(.abortBefore)
        let key = ReconciliationTarget.transaction("demo", change.id)
        let first = try #require(await daemon.review(key))
        try #require(first == clock.now + .seconds(1))
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 1)

        let db = Database(home: fixture.home)
        try db.update {
            try $0.execute(
                """
                CREATE TRIGGER reject_window BEFORE UPDATE ON network_windows
                BEGIN SELECT RAISE(ABORT,'window lost'); END
                """
            )
        }
        clock.advance(by: .seconds(30))
        let now = clock.now
        let next = try #require(await daemon.review(key))
        try #require(next == now + .seconds(1))
        var schedule = Schedule<TransactionID>()
        schedule.request(change.id, at: next)
        try #require(schedule.next == next)
        try #require(schedule.takeDue(at: next - .nanoseconds(1)).isEmpty)
        let due = try #require(schedule.takeDue(at: next).first)
        try #require(due.key == change.id)
        try #require(schedule.takeDue(at: next).isEmpty)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 1)

        try db.update { try $0.execute("DROP TRIGGER reject_window") }
        await peer.arm(.healthy)
        clock.advance(by: now.duration(to: next))
        _ = await daemon.review(key)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 2)
        try #require(try await peer.perform(.inspect).transactions[change.id] == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func lastAutomaticWithdrawalLostOnlyItsReply() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/withdrawalAlreadyApplied"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app", reviewClock: clock)
        let key = ReconciliationTarget.transaction("demo", change.id)
        _ = try await peer.perform(.prepare(change))

        await peer.arm(.abortBefore)
        for _ in 0..<3 {
            _ = await daemon.review(key)
            clock.advance(by: .seconds(30))
        }
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 3)
        await peer.arm(.abortAfter)
        _ = await daemon.review(key)
        try #require(try file.cleanupExhausted(change.id))
        try #require(try await peer.perform(.inspect).receipts[change.id]?.decision == .abort)

        // A fifth attempt would fail. The receipt must suffice.
        await peer.arm(.abortBefore)
        let result = await daemon.endpoint.submit(fixture.request(.project(.down, nil, [])), nil)
        try #require(result.code == 0, "\(result)")
        let operation = try #require(result.operationID)
        try #require(try LocalStorage(home: fixture.home).result(operation)?.code == 0)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(await peer.calls.filter { $0 == .abortAfter }.count == 1)
        try #require(try file.pendingAbort() == nil)
        try #require(try file.acknowledgementInventory().pending.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    /// Block the real transaction key, not a fake admission port. A
    /// registrar that sends directly would still reach the peer.
    @Test func withdrawalCannotRunOnTheReceiver() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/withdrawalOwner"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        _ = try await peer.perform(.prepare(change))
        let store = LocalStorage(home: fixture.home)
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app", reviewClock: clock)
        let review = ReconciliationTarget.transaction("demo", change.id)
        await peer.arm(.abortBefore)
        for _ in 0..<8 {
            _ = await daemon.review(review)
            clock.advance(by: .seconds(30))
        }
        try #require(try file.cleanupExhausted(change.id))
        let owner = try #require(try file.remoteAbort(change.id))
        let down = fixture.request(.project(.down, nil, []))
        await peer.arm(.healthy)

        try file.db.update {
            try $0.execute(
                """
                CREATE TRIGGER refuse_admission BEFORE INSERT ON requests
                WHEN NEW.action='down' BEGIN SELECT RAISE(ABORT, 'admission refused'); END
                """
            )
        }
        let denied = await daemon.endpoint.submit(down, nil)
        try #require(denied.code == 1 && denied.operationID == nil)
        try #require(denied.stderr.contains("admission refused"), "\(denied.stderr)")
        try file.db.update { try $0.execute("DROP TRIGGER refuse_admission") }
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)

        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        let key = ResourceQueue.Key.networkDecision(change.id)
        let occupied = try await daemon.launches.resources.submit(
            ResourceAction(key) {
                for await _ in hold.stream {}
            },
            as: key
        )
        let blocked = await daemon.endpoint.submit(down, nil)
        hold.continuation.finish()
        try await occupied.value()
        let attempt = try #require(blocked.operationID)
        try #require(blocked.code == 1, "\(blocked)")
        try #require(try store.result(attempt)?.code == 1)
        try #require(try file.remoteAbort(change.id) == owner)
        try #require(try file.cleanupExhausted(change.id))
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(try await peer.perform(.inspect).transactions[change.id] == "demo")

        _ = await daemon.review(review)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        let retry = await daemon.endpoint.submit(down, nil)
        try #require(retry.code == 0, "\(retry)")
        let accepted = try #require(retry.operationID)
        try #require(accepted != attempt)
        try #require(try store.result(accepted)?.code == 0)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(try file.pendingAbort() == nil)
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    /// The live down may expire during the peer's response. Its observer
    /// still sees the result, but that response cannot authorize deletion.
    @Test func withdrawalIsNotDeletionAdmission() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/withdrawalExpiry"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let up = fixture.request(.project(.up, ["app": fixture.connected], []))
        try #require(await daemon.handle(up).code == 0)
        let files = try ContainerFiles(
            home: fixture.home,
            project: "demo",
            service: "app",
            reviewClock: clock
        )
        let original = try #require(try files.load())
        let guest = try #require(await runtime.current)
        let declaration = try #require(try await peer.perform(.inspect).declarations["demo"])
        var change = NetworkChange(project: "demo", requests: [:])
        change.desired = declaration
        change.base = declaration.revision
        try await exhaust(change, in: daemon, peer: peer, clock: clock)
        let down = fixture.request(.project(.down, nil, []))
        let partial = fixture.request(.project(.down, nil, ["app"]))
        _ = await daemon.endpoint.submit(partial, nil)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(await guest.code == nil)

        await peer.observeAbort { clock.advance(by: .seconds(31)) }
        let response = await daemon.endpoint.submit(down, nil)
        let id = try #require(response.operationID)
        try #require(response.code == 1)
        try #require(try LocalStorage(home: fixture.home).result(id)?.code == 1)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(try files.pendingAbort() == nil)

        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        try #require(try files.load() == original)
        try #require(await guest.code == nil)
        try #require(await runtime.launchRequests == 1)
        let fresh = await daemon.endpoint.submit(down, nil)
        try #require(fresh.code == 0 && fresh.operationID != id)
        try #require(try files.load() == nil)
        try #require(await guest.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func exhaustedHandoffAllowsOnlyRegisteredWithdrawal() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/withdrawalAndShutdown"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime, clock: clock)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        try await exhaust(change, in: first, peer: peer, clock: clock)
        let marker = ShutdownHandoff(home: fixture.home)
        try marker.record(.network)
        for _ in 0..<3 { try marker.beginAutomaticRecovery() }

        let next = try await fixture.setup(runtime, clock: clock)
        _ = await next.review(.transaction("demo", change.id))
        _ = await next.handle(fixture.request(.project(.down, nil, ["app"])))
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(try await peer.perform(.inspect).transactions[change.id] == "demo")

        let result = await next.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code == 0, "\(result.stderr)")
        let request = try #require(result.operationID)
        try #require(try LocalStorage(home: fixture.home).result(request)?.code == 0)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func withdrawalPreservesTheHostsExistingAttempt() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/withdrawalHostRetry"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()

        await peer.holdHost(true)
        let daemon = Daemon(home: fixture.home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: fixture.home))
        let retry = try #require(await daemon.hostRetries.entries[fixture.owner])
        let declaration = try #require(try await peer.perform(.inspect).declarations["demo"])
        var change = NetworkChange(project: "demo", requests: [:])
        change.desired = declaration
        change.base = declaration.revision
        try await exhaust(change, in: daemon, peer: peer, clock: clock, delays: [3, 10, 14, 14, 14, 0])

        await peer.holdHost(false)
        await peer.observeAbort { clock.advance(by: .seconds(31)) }
        let result = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code == 1 && result.operationID != nil)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        let pending = try #require(await daemon.hostRetries.entries[fixture.owner])
        try #require(pending.attempt.diagnosticID == retry.attempt.diagnosticID)
        try #require(pending.deadline == retry.deadline && clock.now < retry.deadline)
        try #require(await runtime.launchRequests == 1)

        clock.advance(by: clock.now.duration(to: retry.deadline))
        _ = await daemon.review(.home)
        try await daemon.waitForHostIdle()
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private func exhaust(
        _ change: NetworkChange,
        in daemon: Daemon,
        peer: MeasuredNetwork,
        clock: ManualClock,
        delays: [Int] = Array(repeating: 30, count: 8)
    ) async throws {
        _ = try await peer.perform(.prepare(change))
        await peer.arm(.abortBefore)
        for delay in delays {
            _ = await daemon.review(.transaction(change.project, change.id))
            clock.advance(by: .seconds(delay))
        }
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        await peer.arm(.healthy)
    }

    @Test(arguments: [false, true])
    func withdrawalRequiresItsOriginalRegistration(afterDelivery: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/withdrawalReceipt/\(afterDelivery)"])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = MeasuredNetwork()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        try await exhaust(change, in: daemon, peer: peer, clock: clock)
        let store = LocalStorage(home: fixture.home, clock: clock)
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app", reviewClock: clock)
        let home = PreparedHome(storage: store, projects: [:], inherit: store.startupDecisions)
        let replacement = PreparedHome(storage: store, projects: [:], inherit: store.startupDecisions)
        let input = fixture.request(.project(.down, nil, []))
        let request = OperationRequest(
            id: UUID(),
            input: input,
            action: .down,
            membership: nil,
            targets: [],
            expires: clock.wallNow.addingTimeInterval(30)
        )
        let owner = try #require(try home.decisions.withdrawal(for: input))
        let accepted = try home.decisions.accept(owner, for: request)
        try #require(throws: Problem.self) { try replacement.decisionDelivery.withdrawal(accepted) }
        try #require(try store.pendingWithdrawal(accepted.key) == owner)

        let key = Key<Data>("request-declarations", request.id.uuidString)
        let stored = try #require(try file.db.read { try $0.data(key) })
        let snapshot = try await peer.perform(.inspect)
        if afterDelivery {
            let (_, permission) = try home.decisionDelivery.withdrawal(accepted)
            defer { permission.closeDecision() }
            try #require(throws: Problem.self) { try home.decisionDelivery.withdrawal(accepted) }
            try file.db.update { try $0.write(key, nil) }
            let driver = file.networkReview(using: peer, budget: permission)
            await #expect(throws: (any Error).self) {
                try await driver.resolve(.abort(change.id), observed: snapshot, protecting: [])
            }
        } else {
            try file.db.update { try $0.write(key, nil) }
            try #require(throws: (any Error).self) { try home.decisionDelivery.withdrawal(accepted) }
        }
        try file.db.update { try $0.write(key, stored) }
        try #require(throws: Problem.self) { try home.decisionDelivery.withdrawal(accepted) }
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 4)
        try #require(try file.remoteAbort(change.id) == owner)
        try #require(try file.cleanupExhausted(change.id))
        try #require(try store.capture(request.id, response: nil)?.code == 1)
        try #require(await daemon.endpoint.submit(input, nil).code == 0)
        try #require(await peer.calls.filter { $0 == .abortBefore }.count == 5)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: AbortTrace.required)
    func remoteAbort(_ trace: AbortTrace) async throws {
        let trial = try Evidence.Trial([trace.rule])
        let fixture = RecoveryContractTests()
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = MeasuredNetwork()
        let clock = ManualClock(deliverAlarms: false)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        _ = try await peer.perform(.prepare(change))

        var owner = AbortTrace.Owner.peer
        var sends = 0
        var claim: UUID?
        for cut in trace.cuts + [.healthy] {
            let files = try ContainerFiles(home: home, project: "demo", service: "app", reviewClock: clock)
            if let statement = cut.statement {
                try files.db.update {
                    try $0.execute(
                        "CREATE TRIGGER inject AFTER \(statement) BEGIN SELECT RAISE(ABORT,'cut'); END"
                    )
                }
            }
            await peer.arm(cut)
            let prior = await peer.calls.count
            let view = try await peer.perform(.inspect)
            let driver = files.networkReview(using: peer)
            do {
                _ = try await driver.resolve(.idle, observed: view, protecting: [])
                await NetworkCoordinator.deliverNotices(for: view.instance, storage: files, networks: peer)
            } catch {
                guard cut != .healthy else { throw error }
            }
            if cut.statement != nil { try files.db.update { try $0.execute("DROP TRIGGER inject") } }

            let calls = await Array(peer.calls.dropFirst(prior))
            var expected = [AbortTrace.Cut]()
            if owner == .peer || owner == .adopted || owner == .claimed {
                if cut != .intake && cut != .reservation {
                    sends += 1
                    if owner != .claimed { expected += [.claimBefore, .claimAfter] }
                    expected += [.abortBefore, .abortAfter]
                }
            }
            if cut != .settlement { expected += [.ackBefore, .ackAfter] }
            if let end = expected.firstIndex(of: cut) {
                expected = Array(expected[...end])
            } else if cut == .intake || cut == .reservation {
                expected = []
            }
            try #require(calls == expected, "\(trace.rule) \(cut)")

            owner = owner.interrupted(at: cut)
            let observed = try await peer.perform(.inspect)
            let waiting = try files.pendingAbort()
            let window = try files.db.read { try $0.get(files.cleanupAttempts(.abort)) }
            let notices = try files.acknowledgementInventory().pending
            switch owner {
            case .peer:
                try #require(waiting == nil && window == nil && notices.isEmpty)
                try #require(observed.transactions[change.id] == "demo")
            case .adopted, .claimed, .resolved:
                try #require(waiting == change.id && notices.isEmpty)
                let proof = try #require(try files.remoteAbort(change.id))
                if let claim { try #require(claim == proof.claim) }
                claim = proof.claim
                if owner == .resolved {
                    try #require(observed.receipts[change.id]?.decision == .abort)
                } else {
                    try #require(observed.transactions[change.id] == "demo")
                    try #require(
                        observed.preparations[change.id]?.claim == (owner == .claimed ? proof.claim : nil)
                    )
                }
                if sends == 0 {
                    try #require(window == nil)
                } else {
                    let charged = try #require(window)
                    try #require(charged.started == sends - 1)
                    if calls.contains(.claimBefore) || calls.contains(.abortBefore) {
                        let delay = [1, 3, 10][sends - 1]
                        try #require(charged.retryAt == clock.wallNow.addingTimeInterval(Double(delay)))
                        if owner != .resolved {
                            let count = await peer.calls.count
                            await #expect(throws: NetworkRetryDeferred.self) {
                                try await driver.resolve(.idle, observed: observed, protecting: [])
                            }
                            try #require(await peer.calls.count == count)
                        }
                    }
                }
            case .notice:
                try #require(waiting == nil && window == nil && notices.map(\.transaction) == [change.id])
                try #require(observed.transactions.isEmpty)
            case .done:
                try #require(waiting == nil && window == nil && notices.isEmpty)
                try #require(observed.transactions.isEmpty && observed.receipts.isEmpty)
            }
            clock.advance(by: .seconds(10))
        }
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func settledRemotePrepareCannotBeAdoptedTwice() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/inspectionReuse"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = MeasuredNetwork()
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        _ = try await peer.perform(.prepare(change))
        let observation = try await NetworkInspection(inspecting: peer)
        let copy = observation
        let independent = try await NetworkInspection(inspecting: peer)
        let driver = file.networkReview(using: peer)
        _ = try await driver.resolve(.idle, inspection: observation, protecting: [])
        try #require(try file.pendingAbort() == nil)
        try #require(try await peer.perform(.inspect).transactions[change.id] == nil)
        let claims = await peer.calls.filter { $0 == .claimBefore }.count
        try #require(claims == 1)

        let repeated = file.networkReview(using: peer)
        try await #require(throws: UnknownDecision.self) {
            _ = try await repeated.resolve(.idle, inspection: copy, protecting: [])
        }
        try await #require(throws: UnknownDecision.self) {
            _ = try await repeated.resolve(.idle, inspection: independent, protecting: [])
        }
        let current = try await NetworkInspection(inspecting: peer)
        _ = try await repeated.resolve(.idle, inspection: current, protecting: [])
        try #require(await peer.calls.filter { $0 == .claimBefore }.count == claims)
        try #require(try file.pendingAbort() == nil)
        try trial.finish(.passed)
    }
}
