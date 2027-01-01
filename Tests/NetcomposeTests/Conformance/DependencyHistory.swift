import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

// Hold immediate alarms until the first tick. A manual start can then
// publish db without racing the observation immediately before delivery.
private struct DependencyClock: LifecycleClock {
    let timer: ManualClock
    let firstTick: ContinuousClock.Instant

    init() {
        let clock = ManualClock()
        timer = clock
        firstTick = clock.now + .nanoseconds(1)
    }

    var now: ContinuousClock.Instant { timer.now }
    var wallNow: Date { timer.wallNow }
    var minimumResolution: Duration { timer.minimumResolution }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try await timer.sleep(until: max(firstTick, deadline), tolerance: tolerance)
    }
}

extension Daemon {
    // Lose only volatile notification state. The controller, persisted
    // command, operation result and dependency binding are untouched.
    func loseDependencyNotice(_ owner: Owner, disk: ContainerID) async {
        hostRetries.cancel(owner)
        await scheduler().replace(.container(owner, disk), at: nil)
    }
}

enum DependencyRoute: String, CaseIterable {
    case notice, rediscovery, publication

    var actions: [DependencyNode.Action] {
        switch self {
        case .notice: [.stage, .publish, .exit, .attempt, .restore, .attempt]
        case .rediscovery: [.stage, .publish, .exit, .attempt, .lose, .restore, .scan, .attempt]
        case .publication: [.stage, .attempt, .publish, .attempt, .attempt]
        }
    }
}

private struct DependencyTrace {
    let file: ContainerFiles

    init(_ file: ContainerFiles) throws {
        self.file = file
        // An INSERT and the later UPDATE are separate decisions. Keep both
        // even if the row is subsequently overwritten or removed.
        try file.db.update { rows in
            try rows.execute(
                """
                CREATE TABLE dependency_trace(attempt TEXT, disk TEXT, reason TEXT, source TEXT, state TEXT);
                CREATE TRIGGER dependency_reservation AFTER INSERT ON launch_deliveries
                WHEN NEW.service='app' BEGIN
                    INSERT INTO dependency_trace VALUES(NEW.attempt,NEW.container_id,NEW.reason,NEW.source,NEW.state);
                END;
                CREATE TRIGGER dependency_delivery AFTER UPDATE OF state ON launch_deliveries
                WHEN NEW.service='app' BEGIN
                    INSERT INTO dependency_trace VALUES(NEW.attempt,NEW.container_id,NEW.reason,NEW.source,NEW.state);
                END;
                """
            )
        }
    }

    func deliveries() throws -> [[String]] {
        try file.db.read { try $0.select("SELECT * FROM dependency_trace ORDER BY rowid") }
    }

    // Negative probes only. The one successful delivery must come from the daemon.
    func probe(
        _ input: LaunchInput,
        on member: Controller,
        db: DependencySource,
        clock: DependencyClock
    ) throws {
        _ = try member.launches.reserve(
            input,
            sources: ["db": db],
            attempt: UUID(),
            clock: clock,
            command: nil,
            store: file
        )
    }
}


private struct DependencySample {
    let action: DependencyNode.Action
    let visible, published, changed: Bool
    var notice: Bool
    var reservations, starts, sends: Int

    func matches(_ state: DependencyNode) -> Bool {
        notice == state.notice && view == state.view
            && reservations == (state.consumed ? 1 : 0)
            && starts == (state.consumed ? 1 : 0)
            && sends == (state.view.sent ? 1 : 0)
    }

    var view: DependencyNode.View {
        .init(internal: visible, external: published, changed: changed, sent: sends == 1)
    }
}

extension ModelGraph where N == DependencyNode {
    fileprivate func check(_ history: [DependencySample]) throws {
        guard let initial = history.first, initial.action == .stage,
            let root = try start("service", observed: initial.view).first, initial.matches(root)
        else { throw ModelViolation.invalid("Dependency initialization") }

        var states: Set<DependencyNode> = [root]
        for (index, sample) in history.enumerated().dropFirst() {
            let event = ModelEvent<DependencyNode>(sample.action)
            if sample.action == .attempt, let prior = states.first, prior.consumed {
                // Redelivery is a rejected input, not a second enabled TLC action.
                guard states.count == 1, sample.matches(prior),
                    !edges.contains(where: { $0.source == prior && $0.input == event })
                else { throw ModelViolation.invalid("Dependency redelivery changed the receipt") }
                continue
            }
            do {
                let successors = try step(states, event) { $0 == sample.view }
                states = successors.filter(sample.matches)
            } catch {
                throw ModelViolation.invalid("Dependency step \(index) rejected \(sample) (\(error))")
            }
            guard states.count == 1 else {
                throw ModelViolation.invalid("Dependency step \(index) rejected \(sample)")
            }
        }
        guard states.first?.consumed == true else {
            throw ModelViolation.invalid("Dependency never dispatched")
        }
    }

    fileprivate func checkMutations(_ history: [DependencySample]) throws {
        let waiting = try #require(history.firstIndex { $0.action == .attempt })
        let dispatch = try #require(history.firstIndex { $0.action == .attempt && $0.sends == 1 })
        var early = history
        early[waiting].reservations = 1
        try #require(throws: ModelViolation.self) { try check(early) }
        early[waiting].starts = 1
        try #require(throws: ModelViolation.self) { try check(early) }
        early[waiting].sends = 1
        try #require(throws: ModelViolation.self) { try check(early) }
        for count in [0, 2] {
            var unreserved = history
            unreserved[dispatch].reservations = count
            try #require(throws: ModelViolation.self) { try check(unreserved) }
            var wrongStart = history
            wrongStart[dispatch].starts = count
            try #require(throws: ModelViolation.self) { try check(wrongStart) }
            var wrong = history
            wrong[dispatch].sends = count
            try #require(throws: ModelViolation.self) { try check(wrong) }
        }
        if dispatch < history.count - 1 {
            var repeated = history
            repeated[dispatch + 1].sends += 1
            try #require(throws: ModelViolation.self) { try check(repeated) }
        }
        if let lost = history.firstIndex(where: { $0.action == .lose }) {
            var kept = history
            kept[lost].notice = true
            try #require(throws: ModelViolation.self) { try check(kept) }
            try #require(throws: ModelViolation.self) { try check(history.filter { $0.action != .scan }) }
        }
    }
}

extension ModelConformance {
    @Test(arguments: DependencyRoute.allCases)
    func dependencyFromDaemon(_ route: DependencyRoute) async throws {
        let trial = try Evidence.Trial([IndependentHistory.rule("Dependency/\(route.rawValue)")])
        let history = try await LifecycleRegressionTests().dependencyHistory(route)
        let graph = try ModelGraph<DependencyNode>.read(from: directory)
        try graph.check(history)
        try graph.checkMutations(history)
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test(arguments: DependencyRoute.allCases)
    func dependencyDispatch(_ route: DependencyRoute) async throws {
        let trial = try Evidence.Trial(["boundary/executed/dependency/\(route.rawValue)"])
        _ = try await dependencyHistory(route)
        try trial.finish(.passed)
    }

    fileprivate func dependencyHistory(_ route: DependencyRoute) async throws -> [DependencySample] {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = DependencyClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        do {
            let history = try await observeRestart(daemon, runtime: runtime, clock: clock, route: route)
            try #require(history.map(\.action) == route.actions)
            try await daemon.shutdown()
            return history
        } catch {
            await runtime.resumeLaunch()
            try? await daemon.shutdown()
            throw error
        }
    }

    private func observeRestart(
        _ daemon: Daemon,
        runtime: FakeRuntime,
        clock: DependencyClock,
        route: DependencyRoute
    ) async throws -> [DependencySample] {
        let owner = fixture.owner
        let db = Owner(project: owner.project, service: "db")
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let request = fixture.request(.project(.up, ["db": fixture.offline, "app": worker], []))
        await runtime.pauseNextLaunch(service: "app")
        let up = Task { await daemon.handle(request) }
        try await runtime.waitForLaunch()
        let database = try await daemon.workspace(owner.project).existing("db")
        let original = try #require(await runtime.guests[db])
        let uid = try #require(await database.containerID)
        let candidate = try #require(await runtime.gates.first?.transaction)
        let source = database.availability
        let file = try app
        let store = LocalStorage(home: home)
        let baseline = await runtime.launchOwners
        try #require(baseline == [db, owner])

        let trace = try DependencyTrace(file)
        var history = [DependencySample]()
        var reference = original
        var publication = candidate
        func observe(_ action: DependencyNode.Action) async throws {
            let current = try #require(await runtime.guests[db])
            let launches = await runtime.launchOwners
            // The initial up is directly delivered. Once restart owns the
            // request, only the daemon's live index can supply a wakeup.
            let notice: Bool
            if reference === original && (action == .stage || action == .publish) {
                notice = launches == baseline
            } else {
                notice = await daemon.hostRetries.entries[owner] != nil
            }
            let rows = try trace.deliveries()
            let sample = DependencySample(
                action: action,
                visible: source.available(in: publication) == uid,
                published: source.available(in: nil) == uid,
                changed: current !== reference,
                notice: notice,
                reservations: rows.filter { $0.last == "reserved" }.count,
                starts: rows.filter { $0.last == "started" }.count,
                sends: launches.dropFirst(baseline.count).filter { $0 == owner }.count
            )
            history.append(sample)
            if sample.sends == 0 { try #require(rows.isEmpty) }
        }

        try await observe(.stage)
        try #require(source.available(in: candidate) == uid && source.available(in: nil) == nil)
        await runtime.resumeLaunch()
        try #require(await up.value.code == 0)
        try await observe(.publish)
        try #require(source.available(in: nil) == uid)
        let initial = try #require(await runtime.guests[owner])
        let disk = try #require(try file.load()?.id)
        let admission = Mutex<[[String]]>([])
        await initial.pauseBeforeStop {
            let rows = try file.db.read {
                try $0.select(
                    """
                    SELECT m.request,m.candidate,m.disk FROM request_members m JOIN requests r ON r.id=m.request
                    WHERE r.action='restart' AND r.terminal=0 AND m.service='app'
                    """
                )
            }
            admission.withLock { $0 = rows }
            await original.exit(0)
            try await waitFor("db exit during accepted restart") { await database.state == .exited }
        }

        let response = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        let id = try #require(response.operationID)
        try #require(response.code == 2)
        let accepted = try #require(try store.pendingRequest(id))
        try #require(accepted.action == .restart && accepted.targets == ["app": disk])
        try #require(accepted.dependencies(for: "app") == ["db": uid])
        guard case .requested(let reason) = try file.restartIntent(disk) else {
            throw Problem("Missing admitted restart")
        }
        let observed = admission.withLock { $0 }
        try #require(observed == [[id.uuidString, reason.description, disk.description]])
        let pending = try #require(await daemon.hostRetries.entries[owner])
        try #require(pending.waitingFor == [db] && pending.attempt.dependencyTargets == ["db": uid])
        try #require(source.available(in: candidate) == nil && source.available(in: nil) == nil)
        try await observe(.exit)

        func requirePending() async throws {
            try #require(try store.result(id)?.outcomes == ["app": .pending])
            try #require(try file.restartIntent(disk) == .requested(reason))
            try #require(try trace.deliveries().isEmpty)
            try #require(await runtime.launchOwners.filter { $0 == owner }.count == 1)
        }
        _ = await daemon.review(.home)
        try await requirePending()
        try await observe(.attempt)

        // Any later wakeup must come from the dependency or a fresh scan.
        await daemon.scheduler().replace(.home, at: nil)
        if route == .rediscovery {
            await daemon.loseDependencyNotice(owner, disk: disk)
            try #require(await daemon.hostRetries.entries[owner] == nil)
            try await requirePending()
            try await observe(.lose)
        }

        // Publication and recovery expose different generations to the model.
        let witness = Owner(project: owner.project, service: "witness")
        let beforeDelivery = route == .publication ? baseline + [db, witness] : baseline + [db]
        if route == .publication {
            let admitted = try file.launchFixture(.requested(reason))
            let member = try await daemon.workspace(owner.project).existing("app")
            // The second participant can only start after db is internally ready.
            await runtime.pauseNextLaunch(service: witness.service)
            let specs = ["db": fixture.offline, "app": worker, witness.service: worker]
            let start = fixture.request(.project(.up, specs, ["db", witness.service]))
            let task = Task { await daemon.handle(start) }
            try await runtime.waitForLaunch()

            // Start a second projection at the new guest. The restart, UID and
            // command are unchanged. Only this candidate can see db yet.
            reference = try #require(await runtime.guests[db])
            publication = try #require(await runtime.gates.last?.transaction)
            try #require(reference !== original && source.available(in: publication) == uid)
            try #require(source.available(in: nil) == nil)
            history.removeAll()
            try await observe(.stage)
            let wait = try #require(throws: LaunchWait.self) {
                try trace.probe(admitted, on: member, db: source, clock: clock)
            }
            try #require(wait.missing == ["db"] && wait.dependencies == ["db": uid])
            try await requirePending()
            try await observe(.attempt)

            await runtime.resumeLaunch()
            try #require(await task.value.code == 0)
            try #require(LaunchAssessment(admitted.observing(["db": source]), at: clock.now).ready)
        } else {
            try await send(.project(.start, nil, ["db"]), to: daemon)
        }
        try #require(await runtime.guests[db] !== original)
        try #require(source.available(in: nil) == uid)
        try await requirePending()
        try await observe(route == .publication ? .publish : .restore)

        await runtime.pauseNextLaunch(service: "app")
        if route == .rediscovery {
            try #require(await daemon.hostRetries.entries[owner] == nil)
            // Deliver only a key actually returned by the durable inventory.
            let inventory = await daemon.discoverWork(.durable)
            let key = try #require(inventory.first { $0 == .container(owner, disk) })
            _ = await daemon.review(key)
            let rebuilt = try #require(await daemon.hostRetries.entries[owner])
            try #require(rebuilt.attempt == pending.attempt && rebuilt.waitingFor == [db])
            try await requirePending()
            try await observe(.scan)
            await daemon.startReconciliation()
            clock.timer.advance(by: .seconds(30))
        } else {
            // No periodic scan is armed on this route.
            try await clock.timer.waitForAlarm(in: .nanoseconds(1))
            clock.timer.advance(by: .nanoseconds(1))
        }

        try await runtime.waitForLaunch()
        // The guest has not been created. SQLite and driver entry are already observable.
        let sent = try trace.deliveries()
        let attempt = try #require(sent.first?.first)
        let identity = [attempt, disk.description, "restart", reason.description]
        try #require(sent == [identity + ["reserved"], identity + ["started"]])
        try #require(await runtime.launchOwners == beforeDelivery + [owner])
        try #require(await runtime.guests[owner] === initial)
        try #require(await runtime.launches == beforeDelivery.count)
        try await observe(.attempt)
        if route == .publication {
            let member = try await daemon.workspace(owner.project).existing("app")
            let current = try file.launchFixture(.requested(reason))
            let dispatched = try #require(UUID(uuidString: attempt))
            try #require(current.demand == .dispatched(dispatched))
            let rejected = try #require(throws: Problem.self) {
                try trace.probe(current, on: member, db: source, clock: clock)
            }
            try #require(rejected.description.contains("intent rejected"))
            try #require(try trace.deliveries() == sent)
            try await observe(.attempt)
        }

        await runtime.resumeLaunch()
        try await waitFor("admitted restart receipt") { try store.result(id)?.code == 0 }
        try #require(try store.result(id)?.outcomes == ["app": .achieved])
        try #require(try file.restartIntent(disk) == nil)
        try #require(await runtime.guests[owner] !== initial)
        try await daemon.waitForHostIdle()
        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        _ = await daemon.review(.home)
        try #require(try trace.deliveries() == sent)
        try #require(await runtime.launchOwners == beforeDelivery + [owner])
        try #require(await runtime.launches == beforeDelivery.count + 1)
        return history
    }
}
