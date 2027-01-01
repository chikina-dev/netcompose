import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Networking
import Session
import Testing

@testable import Application
@_spi(Persistence) @_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test(arguments: [Action.start, .up])
    func executionDuringRetirement(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/retiring/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let definition = ProjectSpec(name: "demo", services: ["app": fixture.connected])
        let up = ServiceCommand.up(definition, selected: [], build: false)
        let request = fixture.request(action == .up ? up : .project(.start, nil, ["app"]))
        try await send(up, to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let disk = try #require(try app.load()?.id)
        let dir = try app.directory
        for name in ["stdout.log", "stderr.log"] {
            try Data("published".utf8).write(to: dir.appendingPathComponent(name))
        }

        let kept = await daemon.endpoint.submit(request, nil)
        let original = try #require(kept.operationID)
        try #require(kept.code == 0 && kept.identities?["app"] != nil, "\(kept.stderr)")
        try #require(await runtime.launchRequests == 1)
        try #require(await member.interfaceSnapshot != nil)
        try #require(member.availability.available(in: nil) == disk)
        let gate = try #require(await runtime.gates.first)
        try #require(gate.acceptsConnections)

        let exec = Request(
            project: "demo",
            service: "app",
            command: .execute(["read"], interactive: false, tty: false)
        )
        let endpoint = daemon.endpoint
        let connected = SessionIO { _, _ in }
        try #require(await endpoint.streams.stream(exec, io: connected) == 0)
        connected.disconnect()
        try #require(await guest.executions == 1)

        let retiring = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await guest.pauseBeforeStop {
            retiring.continuation.finish()
            for await _ in release.stream {}
        }
        await guest.exit(7)
        for await _ in retiring.stream {}

        let ps = try await send(.status, to: daemon)
        try #require(!ps.stdout.contains("app\trunning"))
        try #require(await member.interfaceSnapshot == nil)
        try #require(member.availability.available(in: nil) == nil)
        try #require(gate.isPublished && !gate.acceptsConnections)
        let io = SessionIO { _, _ in }
        try #require(await endpoint.streams.stream(exec, io: io) != 0)
        try #require(await guest.executions == 1)
        io.disconnect()
        let (status, out, err) = try await member.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try await member.readLogs(out, identity: status.identity) == Data("published".utf8))

        let refused = await daemon.endpoint.submit(request, nil)
        try #require(refused.code != 0)
        try #require(await runtime.launchRequests == 1)
        release.continuation.finish()
        try await waitFor("retirement") { await member.state == .exited }
        try await daemon.shutdown()

        let next = try await fixture.setup(runtime, clock: ManualClock())
        try #require(await next.observeResult(original).code == 0)
        if let id = refused.operationID { try #require(await next.observeResult(id).code != 0) }
        try await send(.project(.start, nil, ["app"]), to: next)
        try #require(await runtime.launchRequests == 2)
        try #require(await next.observeResult(original).code == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func preservationExpiresWhileOtherMemberLaunches(replaced: Bool) async throws {
        let rule = replaced ? "changedGeneration" : "beforeDecision"
        let trial = try Evidence.Trial(["boundary/executed/execution/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.current)
        let member = try await daemon.workspace("demo").existing("app")
        let original = try #require(try app.load()?.id)
        let before = try app.db.read { try $0.get(app.index)?.launchGeneration }
        let specs = ["app": fixture.offline, "other": fixture.offline]

        await runtime.pauseNextLaunch(service: "other")
        let batch = Task { await daemon.handle(fixture.request(.project(.up, specs, []))) }
        do {
            try await runtime.waitForLaunch()
            let pending = try #require(try app.pendingOperation())
            try #require(pending.intent?.members["app"]?.demand == .preserve)
            let target = try #require(pending.intent?.members["app"]?.preserving)
            try #require(member.availability.stillPublishes(target))
            if replaced {
                // Only the durable generation changes. The running handle,
                // command revision and disk still match the proposal.
                let file = try app
                try file.db.update { rows in
                    var intent = try #require(try rows.get(file.index))
                    try #require(intent.launchGeneration == target.attempt)
                    intent.launchGeneration = UUID()
                    try rows.put(file.index, intent)
                }
            } else {
                await guest.exit(0)
                try await waitFor("exit before decision") { !member.availability.stillPublishes(target) }
            }
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        let result = await batch.value
        try #require(result.code != 0)
        let id = try #require(result.operationID)
        try #require(await daemon.observeResult(id).code != 0)
        try #require(try app.load()?.id == original)
        try #require(await runtime.gates.last?.isPublished == false)
        if replaced {
            let file = try app
            try file.db.update { rows in
                var intent = try #require(try rows.get(file.index))
                try #require(intent.launchGeneration != before)
                intent.launchGeneration = before
                try rows.put(file.index, intent)
            }
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


@Test func executionEvidenceRequiresItsOwner() throws {
    let trial = try Evidence.Trial(["compiler/executionObservation"])
    try checkCompilation(
        """
        import Lifecycle
        func reuse(_ decision: borrowing ProjectDecision) -> ProjectDecision {
            return decision
        }
        """,
        rejecting: ["'decision' is borrowed and cannot be consumed"]
    )
    try checkCompilation(
        """
        import Lifecycle
        func start(_ permit: consuming ExecPermit) throws { try permit.begin() }
        """
    )
    try checkCompilation(
        """
        import Lifecycle
        func duplicate(_ permit: consuming ExecPermit) throws {
            try permit.begin()
            try permit.begin()
        }
        """,
        rejecting: ["'permit' consumed more than once"]
    )
    try checkCompilation(
        """
        @_spi(DaemonHost) import Lifecycle
        func boot() -> LaunchScope { .forDaemon() }
        """
    )
    try checkCompilation(
        """
        @_spi(Orchestration) import Lifecycle
        func replace() -> LaunchScope { LaunchScope() }
        """,
        rejecting: ["'LaunchScope' initializer is inaccessible"]
    )
    let intake = """
        @_spi(Orchestration) import Lifecycle
        func stop(_ member: Controller, _ record: Record) throws {
        """
    try checkCompilation(
        intake + """
                let selected = try StopSelection([(member, record)], in: member.launches, including: nil, request: nil)
                _ = try selected.submit(to: member)
            }
            """
    )
    try checkCompilation(
        intake + """
                let raw = StopSubmission([record], including: nil, request: nil)
                _ = try member.stopIntake.acceptStop(raw)
            }
            """,
        rejecting: ["'StopSubmission' initializer is inaccessible"]
    )
    try checkCompilation(
        intake + """
                _ = RemovalStopWriteFailure(CancellationError(), targets: [])
            }
            """,
        rejecting: ["'RemovalStopWriteFailure' initializer is inaccessible"]
    )
    try checkCompilation(
        """
        @_spi(Orchestration) import Lifecycle
        func fakeFailure(_ member: Controller) async {
            if let request = await member.interruptRestart() {
                await member.rejectStopWrite(request)
            }
        }
        """,
        rejecting: ["'interruptRestart' is inaccessible", "'rejectStopWrite' is inaccessible"]
    )
    try checkCompilation(
        """
        import Domain
        @_spi(Orchestration) import Lifecycle
        func register(_ store: any StopStore, _ record: Record, _ tx: TransactionID) throws {
            _ = try store.activateRemovalStop(RemovalStopRequest(record, transaction: tx))
        }
        """,
        rejecting: ["'RemovalStopRequest' initializer is inaccessible"]
    )
    try checkCompilation(
        """
        import Domain
        @_spi(Orchestration) import Lifecycle
        func fabricate(_ id: ContainerID) -> SavedStops {
            SavedStops(group: TransactionID(), members: [id])
        }
        """,
        rejecting: ["'SavedStops' initializer is inaccessible"]
    )
    try checkCompilation(
        intake + """
                let selected = try StopSelection([(member, record)], in: member.launches, including: nil, request: nil)
                _ = try selected.submit(to: member)
                _ = try selected.submit(to: member)
            }
            """,
        rejecting: ["'selected' consumed more than once"]
    )
    try checkCompilation(
        """
        @_spi(Orchestration) import Lifecycle
        func forward(_ value: consuming StopSubmission, to storage: any StopIntake) throws {
            _ = try storage.acceptStop(value)
            _ = try storage.acceptStop(value)
        }
        """,
        rejecting: ["'value' consumed more than once"]
    )
    let source = """
        import Domain
        @_spi(Orchestration) @testable import Lifecycle
        func inspect(_ session: RuntimeSession, _ owner: Owner, _ expected: PublishedGeneration,
                     _ source: DependencySource, _ scope: LaunchScope) {
        """
    try checkCompilation(
        source + """

                _ = session.observation.current.live
                _ = source.stillPublishes(expected)
            }
            """
    )
    try checkCompilation(
        source + """

                _ = ExecPermit(session.observation)
            }
            """,
        rejecting: ["'ExecPermit' initializer is inaccessible"]
    )
    try checkCompilation(
        source + """

                _ = LiveGeneration(session.generation)
            }
            """,
        rejecting: ["'LiveGeneration' initializer is inaccessible"]
    )
    try checkCompilation(
        source + """

                _ = Preservation(owner: owner, expected: expected, source: source, scope: scope)
            }
            """,
        rejecting: ["'Preservation' initializer is inaccessible"]
    )
    try trial.finish(.passed)
}


extension LifecycleRegressionTests {
    @Test func preservedResultRequiresTheOriginalDelivery() async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/retainedDelivery"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock())
        let up = try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let launch = try #require(up.operationID)
        let start = try await send(.project(.start, nil, ["app"]), to: daemon)
        let keep = try #require(start.operationID)
        try await send(.project(.restart, nil, ["app"]), to: daemon)
        for id in [launch, keep] { try #require(await daemon.observeResult(id).code == 0) }

        try app.db.update { rows in
            let changed = try rows.change(
                """
                UPDATE launch_deliveries SET project_id='changed' WHERE attempt IN
                (SELECT attempt FROM request_receipts WHERE request=?)
                """,
                [launch.uuidString]
            )
            try #require(changed == 1)
        }
        for id in [launch, keep] { try #require(await daemon.observeResult(id).code == 1) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func recoverExitBetweenDecisionAndPublication() async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/exitBeforePublication"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        await peer.interrupt(.up, owner: fixture.owner)
        let request = fixture.request(.project(.up, ["app": fixture.connected], []))
        let result = await daemon.handle(request)
        let id = try #require(result.operationID)
        try #require(result.code == 2 && (try app.pendingOperation()?.committed == true))
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let gate = try #require(await runtime.gates.first)
        await guest.rejectStop(true)
        await guest.exit(7)
        try await waitFor("unconfirmed retirement") { await member.failure != nil }
        try #require(await member.obligations.contains(.retireExited))
        try #require(!gate.isPublished && !gate.acceptsConnections)

        await guest.rejectStop(false)
        for _ in 0..<6 {
            clock.advance(by: .seconds(60))
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
            if try app.pendingOperations().isEmpty { break }
        }
        try #require(try app.pendingOperations().isEmpty)
        try #require(await daemon.observeResult(id).code == 0)
        try #require(await member.state == .exited)
        try #require(await member.lastExit == 7)
        try #require(gate.isPublished && !gate.acceptsConnections)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func waitingForDependentStopClosesNewConnections() async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/dependentStop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.connected, "web": web], []), to: daemon)
        let gate = try #require(await runtime.gates.first)
        let appGuest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        try #require(gate.acceptsConnections)

        await dependent.rejectStop(true)
        let response = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(response.code != 0)
        try #require(await appGuest.code == nil)
        try #require(gate.isPublished && !gate.acceptsConnections)

        await dependent.rejectStop(false)
        try await send(.project(.stop, nil, []), to: daemon)
        try #require(await appGuest.code != nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func useWhileDependentStops(wholeProject: Bool) async throws {
        let selection = wholeProject ? "all" : "partial"
        let trial = try Evidence.Trial(["boundary/executed/execution/stopSelection/\(selection)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.connected, "web": web], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let gate = try #require(await runtime.gates.first)
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        let dir = try app.directory
        for name in ["stdout.log", "stderr.log"] {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }
        let (_, existing, other) = try await member.openLogs()
        defer {
            try? existing.close()
            try? other.close()
        }

        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await dependent.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in resume.stream {}
            throw Problem("Dependent has not stopped")
        }
        let prepared = AsyncStream<Void>.makeStream()
        let begin = AsyncStream<Void>.makeStream()
        defer { begin.continuation.finish() }
        await guest.pauseBeforeExecution {
            prepared.continuation.finish()
            for await _ in begin.stream {}
        }
        let exec = Task { try await member.execute(["read"], mode: .detached) }
        for await _ in prepared.stream {}
        let request = fixture.request(.project(.stop, nil, wholeProject ? [] : ["web"]))
        let pending = Task { await daemon.handle(request) }
        for await _ in entered.stream {}

        begin.continuation.finish()
        if wholeProject {
            await #expect(throws: Problem.self) { try await exec.value }
            #expect(await guest.executions == 0)
        } else {
            try #require(try await exec.value == 0)
        }

        let expected: State = wholeProject ? .stopping : .running
        func checkAccess() async throws {
            try #require(await guest.code == nil)
            try #require(try app.load()?.manuallyStopped == wholeProject)
            let ps = try await send(.status, to: daemon)
            #expect(ps.stdout.contains("app\t\(expected.rawValue)\t"))
            #expect(await member.state == expected)
            #expect((await member.interfaceSnapshot == nil) == wholeProject)
            #expect((member.availability.available(in: nil) == nil) == wholeProject)
            #expect(gate.isPublished && gate.acceptsConnections != wholeProject)
            let count = await guest.executions
            let exec = Request(
                project: "demo",
                service: "app",
                command: .execute(["read"], interactive: false, tty: false)
            )
            let io = SessionIO { _, _ in }
            let response = await daemon.endpoint.streams.stream(exec, io: io)
            io.disconnect()
            #expect((response != 0) == wholeProject)
            #expect(await guest.executions == count + (wholeProject ? 0 : 1))
            let (_, out, err) = try await member.openLogs()
            defer {
                try? out.close()
                try? err.close()
            }
            try #require(try out.readToEnd() == Data("stdout.log".utf8))
            try #require(try err.readToEnd() == Data("stderr.log".utf8))
        }
        try await checkAccess()
        try #require(
            try await member.readLogs(existing, identity: member.identity) == Data("stdout.log".utf8)
        )
        resume.continuation.finish()
        let response = await pending.value
        try #require(response.code != 0 && response.operationID != nil)
        try await checkAccess()

        await dependent.observeStop {}
        try await send(.project(.stop, nil, []), to: daemon)
        try #require(await guest.code != nil)
        try #require(!gate.acceptsConnections)
        try await send(.project(.start, nil, ["app"]), to: daemon)
        try #require(await runtime.gates.last?.acceptsConnections == true)
        try #require(!gate.acceptsConnections)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func downFencesDependenciesBeforePhysicalStop() async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/downSelection"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.connected, "web": web], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let gate = try #require(await runtime.gates.first)
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        let dir = try app.directory
        for name in ["stdout.log", "stderr.log"] {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }

        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await dependent.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let pending = Task { await daemon.handle(fixture.request(.project(.down, nil, []))) }
        for await _ in entered.stream {}
        #expect(try app.load()?.manuallyStopped == true)
        #expect(await guest.code == nil)
        #expect(await member.state == .stopping)
        #expect(gate.isPublished && !gate.acceptsConnections)
        #expect(member.availability.available(in: nil) == nil)
        let (_, out, err) = try await member.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try out.readToEnd() == Data("stdout.log".utf8))
        resume.continuation.finish()
        let down = await pending.value
        try #require(down.code == 0, "\(down.stderr)")
        try #require(try app.load() == nil)
        try #require(await guest.code != nil)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try #require(await runtime.gates.last?.acceptsConnections == true)
        try #require(!gate.acceptsConnections)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func shutdownRevokesUseBeforeGuestDrain() async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/shutdown"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let gate = try #require(await runtime.gates.first)
        let guest = try #require(await runtime.current)
        let member = try await daemon.workspace("demo").existing("app")
        let dir = try app.directory
        for name in ["stdout.log", "stderr.log"] {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await guest.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }

        await daemon.beginShutdown()
        #expect(gate.isPublished && !gate.acceptsConnections)
        #expect(member.availability.available(in: nil) == nil)
        #expect(await member.state == .stopping)
        let draining = Task { try await daemon.shutdown() }
        for await _ in entered.stream {}
        #expect(await member.state == .stopping)
        let (_, out, err) = try await member.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try out.readToEnd() == Data("stdout.log".utf8))
        resume.continuation.finish()
        try await draining.value
        try #require(try app.load()?.manuallyStopped == false)
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    enum RemovalInterruption: String, CaseIterable {
        case priorStop, stopWrite, dependentWrite, commit
    }

    @Test(arguments: RemovalInterruption.allCases)
    func removalFailureStillWaitsForDependents(_ fault: RemovalInterruption) async throws {
        let mode = fault.rawValue
        let failedStop = fault == .priorStop
        let trial = try Evidence.Trial(["boundary/executed/execution/removalOrder/\(mode)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let file = try app
        let record = try #require(try file.load())
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        if failedStop {
            await guest.rejectStop(true)
            let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
            try #require(stop.code != 0)
            try #require(await guest.code == nil)
            await guest.rejectStop(false)
        } else if fault == .commit {
            try file.db.update { rows in
                try rows.execute(
                    """
                    CREATE TABLE stop_parent(id INTEGER PRIMARY KEY);
                    CREATE TABLE stop_child(parent INTEGER REFERENCES stop_parent(id) DEFERRABLE INITIALLY DEFERRED);
                    CREATE TRIGGER fail_removal AFTER UPDATE OF manual_stop ON disks
                    WHEN NEW.manual_stop=1 AND NEW.container_id='\(record.id.description)'
                    BEGIN INSERT INTO stop_child VALUES(1); END
                    """
                )
            }
        } else {
            let target = fault == .dependentWrite ? "web" : "app"
            let member = try await daemon.workspace("demo").existing(target)
            let disk = try #require(await member.containerID)
            try file.db.update { rows in
                try rows.execute(
                    """
                    CREATE TRIGGER fail_removal BEFORE UPDATE OF manual_stop ON disks
                    WHEN NEW.manual_stop=1 AND NEW.container_id='\(disk.description)'
                    BEGIN SELECT RAISE(ABORT,'\(target) stop fault'); END
                    """
                )
            }
        }
        await dependent.rejectStop(true)
        let down = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try #require(down.code != 0, "\(down)")
        if !failedStop {
            let expected =
                switch fault {
                case .commit: "FOREIGN KEY constraint failed"
                case .dependentWrite: "web stop fault"
                case .stopWrite: "app stop fault"
                case .priorStop: throw Problem("Unexpected stop fault")
                }
            try #require(down.stderr.contains(expected), "\(down.stderr)")
            try file.db.update { try $0.execute("DROP TRIGGER fail_removal") }
            let webFiles = try ContainerFiles(home: home, project: "demo", service: "web")
            let webRecord = try #require(try webFiles.load())
            try #require(try file.load()?.manuallyStopped == false)
            try #require(!webRecord.manuallyStopped)
            try #require(try file.pendingStopGroup(for: record) == nil)
            try #require(try webFiles.pendingStopGroup(for: webRecord) == nil)
        }
        try #require(await dependent.code == nil)
        try #require(await guest.code == nil)
        try #require(try file.load()?.id == record.id)
        let key = ReconciliationTarget.container(fixture.owner, record.id)
        _ = await daemon.review(key)
        try #require(await guest.code == nil)
        await dependent.rejectStop(false)
        if !failedStop {
            let web = Owner(project: "demo", service: "web")
            let member = try await daemon.workspace("demo").existing("web")
            let disk = try #require(await member.containerID)
            _ = await daemon.review(.container(web, disk))
            _ = await daemon.review(key)
            try #require(await dependent.code == 0)
            try #require(await guest.code == 0)
        }
        try await send(.project(.down, nil, []), to: daemon)
        try #require(await guest.code == 0)
        try #require(await dependent.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private actor StopReviewPeer: NetworkService {
    private let network = FakeRuntime().networks
    private var interrupted = false
    private(set) var losses = 0

    func interruptNextSurvey() { interrupted = true }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        if interrupted {
            interrupted = false
            losses += 1
            throw Problem("Lost network survey")
        }
        return try await network.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        try await network.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [Action.stop, .down])
    func shutdownAttemptsEveryVMWithAStopOutstanding(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/shutdownOrder/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.connected, "web": web], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        await dependent.rejectStop(true)
        let failed = await daemon.handle(fixture.request(.project(action, nil, [])))
        try #require(failed.code != 0)

        let files = try ContainerFiles(home: home, project: "demo", service: "web")
        let record = try #require(try files.load())
        let group = try #require(try files.pendingStop(for: record))
        let id = try #require(try app.load()?.id)
        _ = await daemon.review(.container(fixture.owner, id))
        try #require(await guest.code == nil)

        let failure = try await #require(throws: (any Error).self) { try await daemon.shutdown() }
        try #require(String(describing: failure).contains("web"))
        try #require(await guest.code == 0)
        try #require(await dependent.code == nil)
        try #require(try files.pendingStop(for: record) == group)
        try trial.finish(.passed)
    }

    @Test func serviceOutsideTheRequestKeepsAccess() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/foreignStopTarget"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline, "peer": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        let command = fixture.request(.project(.stop, nil, ["peer"]))
        let request = OperationRequest(
            id: UUID(),
            input: command,
            action: .stop,
            membership: try files.membership(),
            targets: ["peer"],
            expires: Date().addingTimeInterval(30)
        )
        try #require(throws: StopSuperseded.self) {
            _ = try StopSelection([(member, record)], in: member.launches, including: nil, request: request)
                .submit(to: member)
        }
        try #require(member.availability.available(in: nil) == record.id)
        try #require(try files.load() == record)
        try #require(await daemon.handle(command).code == 0)
        try #require(await member.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func aForeignWriterRejectsTheStopBeforeClosingAccess() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/foreignStopWriter"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let specs = ["app": fixture.offline]
        try await send(.project(.up, specs, []), to: daemon)
        let otherProject = await daemon.workspace("other")
        _ = try await otherProject.run(.up, specs: specs, selected: [])
        let first = try await daemon.workspace("demo").existing("app")
        let second = try await otherProject.existing("app")
        let files = try app
        let record = try #require(try files.load())

        try #require(throws: StopSuperseded.self) {
            _ = try StopSelection([(first, record)], in: first.launches, including: nil, request: nil)
                .submit(to: second)
        }
        try #require(try files.load() == record)
        try #require(first.availability.available(in: nil) == record.id)
        try #require(await first.state == .running)
        try #require(await second.state == .running)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(await first.state == .stopped)
        try #require(await second.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func anotherControllerCannotReplaceTheResidentOwner() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/residentOwner"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        let original = try #require(await member.residentAttempt)
        let guest = try #require(await runtime.current)
        let duplicate = try Controller(storage: files, runtime: runtime, launches: member.launches)
        let revision = try files.db.read { try $0.get(files.index)?.commandRevision }

        try await #require(throws: StopSuperseded.self) { try await duplicate.apply(.start) }
        try #require(throws: Problem.self) {
            try member.launches.register(
                VMGeneration(container: record.id, attempt: UUID()),
                for: duplicate.identity,
                service: "app",
                dependencies: [],
                project: duplicate.publications
            )
        }
        let live = try member.launches.resident(record.id, ownedBy: member.identity)
        try #require(live?.attempt == original)
        try #require(try files.db.read { try $0.get(files.index)?.commandRevision } == revision)
        try #require(await runtime.launchRequests == 1)
        try #require(await guest.code == nil)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(await guest.code == 0)
        try await send(.project(.start, nil, ["app"]), to: daemon)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func mutationSlotAloneCannotRetireOrRegisterAnotherOwnersVM() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/stopAuthority"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let files = try app
        let record = try #require(try files.load())
        let duplicate = try Controller(storage: files, runtime: runtime, launches: member.launches)
        try #require(throws: StopSuperseded.self) {
            _ = try StopSelection([(duplicate, record)], in: member.launches, including: nil, request: nil)
        }
        let membership = try #require(try files.membership())
        let cold = try VerifiedStops(targets: ["app": record.id], membership: membership)
        try #require(throws: StopSuperseded.self) {
            _ = try StopSelection([], in: member.launches, including: cold, request: nil)
        }
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            await #expect(throws: Problem.self) {
                try await member.haltMember(for: TransactionID(), using: permit)
            }
            let empty = SavedStops(group: TransactionID(), members: [])
            await #expect(throws: Problem.self) {
                try await member.completeStop(.success(empty), using: permit)
            }
            let foreign = SavedStops(group: TransactionID(), members: [record.id])
            await #expect(throws: Problem.self) {
                try await member.completeStop(.success(foreign), using: permit)
            }
        }
        try #require(try files.pendingStop(for: record) == nil)
        try #require(try files.load()?.manuallyStopped == false)
        try #require(await guest.code == nil)
        try #require(member.availability.available(in: nil) == record.id)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(await guest.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopSelectionCannotFollowAnotherExecution() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/expiredSelection"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        let prior = try StopSelection([(member, record)], in: member.launches, including: nil, request: nil)
        let old = try #require(await runtime.current)
        try await send(.project(.restart, nil, ["app"]), to: daemon)
        let current = try #require(await runtime.current)
        try #require(await old.code == 0)
        do {
            _ = try prior.submit(to: member)
            throw Problem("A stale selection stopped the successor")
        } catch is StopSuperseded {}
        try #require(try files.load()?.manuallyStopped == false)
        try #require(await current.code == nil)
        try #require(member.availability.available(in: nil) == record.id)

        await current.rejectStop(true)
        let command = fixture.request(.project(.stop, nil, ["app"]))
        let failed = await daemon.handle(command)
        try #require(failed.code == 1)
        let saved = try #require(try files.pendingStopGroup(for: record))
        let other = try Controller(storage: files, runtime: runtime, launches: member.launches)
        try await #require(throws: StopSuperseded.self) {
            try await other.stoppedTarget(for: TransactionID())
        }
        _ = try await Controller.withMutations([other]) { slots in
            await #expect(throws: StopSuperseded.self) {
                try await other.completeStop(.success(saved), using: slots.permit(for: other))
            }
        }
        try #require(try files.pendingStopGroup(for: record)?.group == saved.group)
        await current.rejectStop(false)
        _ = await daemon.review(.container(member.owner, record.id))
        try #require(await current.code == 0)
        let stopped = try await member.stoppedTarget(for: saved.group)
        try #require(stopped.id == record.id)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true], [false, true])
    func withdrawnRemovalRetainsEveryStopAfterFirstFence(direct: Bool, olderStop: Bool) async throws {
        let boundary =
            direct
            ? "boundary/constructed/execution/removalOrder"
            : "boundary/executed/execution/withdrawnGroup"
        try await verifyWithdrawal(
            direct: direct,
            olderStop: olderStop,
            writeFailure: false,
            evidence: olderStop ? boundary + "/prior" : boundary
        )
    }

    @Test func failedRemovalTransfersEvenUndeliveredStops() async throws {
        try await verifyWithdrawal(
            direct: false,
            olderStop: false,
            writeFailure: true,
            evidence: "boundary/constructed/execution/missingDelivery"
        )
    }

    private func verifyWithdrawal(
        direct: Bool,
        olderStop: Bool,
        writeFailure: Bool,
        evidence: String
    ) async throws {
        let trial = try Evidence.Trial([evidence])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let members = await daemon.workspace("demo").targets([])
        let guest = try #require(await runtime.guests[fixture.owner])
        let peer = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        let files = try app
        let webFiles = try ContainerFiles(home: home, project: "demo", service: "web")
        let original = try #require(try files.load())
        let dependent = try #require(try webFiles.load())
        if olderStop {
            await guest.rejectStop(true)
            let earlier = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
            try #require(earlier.code != 0)
            try #require(try files.pendingStopGroup(for: original)?.members == [original.id])
            await guest.rejectStop(false)
        }

        let selection = try await Controller.withMutations(members) { slots in
            var work = [Work]()
            for member in members {
                let item = try await member.memberDemand(.down, spec: nil, using: slots.permit(for: member))
                work.append(try #require(item))
            }
            return try await ProjectResources.submit(work, networks: runtime.networks)
        }
        guard case .project(let project) = selection else { throw Problem("Missing removal") }
        let tx = project.transaction
        var inventory = try CandidateInventory(project)
        try await inventory.apply(.network(tx))
        let first = olderStop ? "web" : "app"
        let target = try #require(try project.snapshot().status.members[first]?.target)
        if writeFailure {
            try failStopWrites(in: files)
            let failure = try await #require(throws: (any Error).self) {
                try await inventory.apply(.container(tx, target))
            }
            try #require(String(describing: failure).contains("stop fault"))
            try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }
            for owner in members { try #require(await owner.obligations.contains(.saveStop)) }
        } else if direct {
            let participant = try #require(members.first { $0.owner.service == first })
            try await Controller.withMutations([participant]) { slots in
                let permit = try slots.permit(for: participant)
                let item = try #require(try await participant.memberDemand(.down, spec: nil, using: permit))
                let publication = LaunchPublication(BatchPublication(transaction: tx))
                try await participant.enroll(
                    item,
                    allocation: nil,
                    publication: publication,
                    waitingFor: StopBlockers([])
                )
                if !olderStop {
                    await #expect(throws: Problem.self) {
                        try await participant.haltMember(for: tx, using: permit)
                    }
                }
            }
        } else {
            try await inventory.apply(.container(tx, target))
        }
        for owner in members {
            let expected: State = olderStop && owner.owner == fixture.owner ? .failed : .stopping
            try #require(await owner.state == expected)
            try #require(owner.availability.available(in: nil) == nil)
        }
        if writeFailure {
            try #require(try files.pendingStopGroup(for: original) == nil)
            try #require(try webFiles.pendingStopGroup(for: dependent) == nil)
        } else {
            try #require(try files.pendingStopGroup(for: original)?.members == [original.id, dependent.id])
            try #require(try webFiles.pendingStopGroup(for: dependent)?.group == tx)
        }

        try project.beginWithdrawal(failure: "interrupted after first stop")
        await #expect(throws: (any Error).self) { try await selection.result() }
        let key = ReconciliationTarget.container(fixture.owner, original.id)
        _ = await daemon.review(key)
        try #require(await guest.code == nil)
        try #require(await peer.code == nil)
        _ = await daemon.review(.container(Owner(project: "demo", service: "web"), dependent.id))
        _ = await daemon.review(key)
        try #require(await peer.code == 0)
        try #require(await guest.code == 0)
        try #require(try files.load()?.id == original.id)
        try #require(try webFiles.load()?.id == dependent.id)
        try #require(try files.pendingStopGroup(for: original) == nil)
        try #require(try webFiles.pendingStopGroup(for: dependent) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func removalCannotOvertakeANewerStopGroup() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/obsoleteRemoval"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let view = await daemon.workspace("demo")
        let service = try await view.existing("app")
        let dependent = try await view.existing("web")
        let guest = try #require(await runtime.guests[fixture.owner])
        let peer = try #require(await runtime.guests[dependent.owner])

        let selection = try await Controller.withMutations([service]) { slots in
            let work = try await service.memberDemand(.down, spec: nil, using: slots.permit(for: service))
            return try await ProjectResources.submit([try #require(work)], networks: runtime.networks)
        }
        guard case .project(let project) = selection else { throw Problem("Missing removal") }
        let tx = project.transaction
        var queue = try CandidateInventory(project)
        try await queue.apply(.network(tx))
        let target = try #require(try project.snapshot().status.members["app"]?.target)
        try await queue.apply(.container(tx, target))

        let files = try app
        let webFiles = try ContainerFiles(home: home, project: "demo", service: "web")
        let record = try #require(try files.load())
        let other = try #require(try webFiles.load())
        let saved = try StopSelection(
            [(service, record), (dependent, other)],
            in: service.launches,
            including: nil,
            request: nil
        ).submit(to: service)
        try #require(saved.group != tx)
        _ = try await Controller.withMutations([service]) { slots in
            await #expect(throws: StopSuperseded.self) {
                try await service.haltMember(for: tx, using: slots.permit(for: service))
            }
        }
        try #require(await guest.code == nil)
        try #require(await peer.code == nil)
        try #require(try files.pendingStopGroup(for: record)?.group == saved.group)

        try project.beginWithdrawal(failure: "superseded removal")
        await #expect(throws: (any Error).self) { try await selection.result() }
        _ = await daemon.review(.container(dependent.owner, other.id))
        _ = await daemon.review(.container(service.owner, record.id))
        try #require(await peer.code == 0)
        try #require(await guest.code == 0)
        try #require(try files.load()?.id == record.id)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopReceiptRequiresTheCurrentGroupAndDependentAbsence() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/stopOrder"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let view = await daemon.workspace("demo")
        let appOwner = try await view.existing("app")
        let webOwner = try await view.existing("web")
        let files = try app
        let webFiles = try ContainerFiles(home: home, project: "demo", service: "web")
        let record = try #require(try files.load())
        let dependent = try #require(try webFiles.load())
        let guest = try #require(await runtime.guests[fixture.owner])
        let peer = try #require(await runtime.guests[webOwner.owner])

        func accept(_ targets: [(Controller, Record)]) throws -> SavedStops {
            try StopSelection(targets, in: appOwner.launches, including: nil, request: nil).submit(
                to: appOwner
            )
        }
        try failStopWrites(in: files)
        let failed = try #require(throws: StopPersistenceFailure.self) { try accept([(appOwner, record)]) }
        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }
        let previous = try accept([(appOwner, record)])
        let current = try accept([(appOwner, record), (webOwner, dependent)])
        _ = try await Controller.withMutations([appOwner]) { slots in
            await #expect(throws: StopSuperseded.self) {
                try await appOwner.completeStop(.failure(failed), using: slots.permit(for: appOwner))
            }
        }
        try #require(await guest.code == nil)
        for receipt in [previous, current] {
            _ = try await Controller.withMutations([appOwner]) { slots in
                await #expect(throws: Problem.self) {
                    try await appOwner.completeStop(.success(receipt), using: slots.permit(for: appOwner))
                }
            }
            try #require(await guest.code == nil)
            try #require(await peer.code == nil)
            try #require(try files.pendingStopGroup(for: record)?.group == current.group)
        }
        _ = await daemon.review(.container(webOwner.owner, dependent.id))
        _ = await daemon.review(.container(appOwner.owner, record.id))
        try #require(await peer.code == 0)
        try #require(await guest.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func failedGroupRetainsOrderWhenDeliveredDirectly() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/failedStopOrder"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let view = await daemon.workspace("demo")
        let appOwner = try await view.existing("app")
        let webOwner = try await view.existing("web")
        let files = try app
        let webFiles = try ContainerFiles(home: home, project: "demo", service: "web")
        let record = try #require(try files.load())
        let dependent = try #require(try webFiles.load())
        let guest = try #require(await runtime.guests[fixture.owner])
        let peer = try #require(await runtime.guests[webOwner.owner])

        try failStopWrites(in: files)
        let failure = try #require(throws: StopPersistenceFailure.self) {
            try StopSelection(
                [(appOwner, record), (webOwner, dependent)],
                in: appOwner.launches,
                including: nil,
                request: nil
            ).submit(to: appOwner)
        }
        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }
        func deliver(_ owner: Controller) async throws {
            _ = try await Controller.withMutations([owner]) { slots in
                await #expect(throws: Problem.self) {
                    try await owner.completeStop(.failure(failure), using: slots.permit(for: owner))
                }
            }
        }
        try await deliver(appOwner)
        let key = ReconciliationTarget.container(appOwner.owner, record.id)
        _ = await daemon.review(key)
        try #require(await guest.code == nil)
        try #require(await peer.code == nil)
        try await deliver(webOwner)
        try #require(await peer.code == 0)
        _ = await daemon.review(.container(webOwner.owner, dependent.id))
        _ = await daemon.review(key)
        try #require(await guest.code == 0)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try webFiles.load()?.manuallyStopped == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func inactiveStopRequiresTheRegisteredGroup() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/inactiveStop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let service = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": service], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await waitFor("retry scheduled") { await member.restartDeadline != nil }
        let deadline = try #require(await member.restartDeadline)
        try #require(await !member.hasGuest)

        let receipt = SavedStops(group: TransactionID(), members: [record.id])
        _ = try await Controller.withMutations([member]) { slots in
            await #expect(throws: Problem.self) {
                try await member.completeStop(.success(receipt), using: slots.permit(for: member))
            }
        }
        try #require(await member.restartDeadline == deadline)
        try #require(await member.record?.manuallyStopped == false)
        try #require(try files.load()?.manuallyStopped == false)
        clock.advance(by: .seconds(1))
        _ = await daemon.review(.container(member.owner, record.id))
        try await waitFor("retry launched") { await runtime.launchRequests == 2 }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func failedRemovalIntakeStaysWithItsVM(replace: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/removalAttempt/\(replace)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER fail_intake BEFORE UPDATE OF command_revision ON containers
                BEGIN SELECT RAISE(ABORT, 'head fault'); END
                """
            )
        }
        let tx = TransactionID()
        let failure = try #require(throws: RemovalIntakeFailure.self) {
            try files.db.update { rows in
                let project = try #require(try rows.get(files.projectKey))
                try files.acceptRemovalHeads(["app": record.id], group: tx, metadata: project, in: rows)
            }
        }
        try files.db.update { try $0.execute("DROP TRIGGER fail_intake") }

        if replace {
            try await send(.project(.stop, nil, ["app"]), to: daemon)
            try await send(.project(.start, nil, ["app"]), to: daemon)
        }
        let guest = try #require(await runtime.current)
        let inherited = await member.inheritFailedRemoval(failure)
        try #require(inherited == !replace)
        try #require(await !member.inheritFailedRemoval(failure))
        _ = await daemon.review(.container(member.owner, record.id))
        try #require(try files.load()?.manuallyStopped == !replace)
        if replace {
            try #require(await guest.code == nil)
            try #require(member.availability.available(in: nil) == record.id)
        } else {
            try #require(await guest.code == 0)
            try #require(try files.db.read { try $0.get(files.index)?.head?.operation } == tx)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func aFailedStopCannotAcquireTheNextVM() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/execution/oldStopFailure"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let record = try #require(try files.load())
        let original = try StopSelection(
            [(member, record)],
            in: member.launches,
            including: nil,
            request: nil
        )
        try failStopWrites(in: files)
        let failure: StopPersistenceFailure
        do {
            _ = try original.submit(to: member)
            throw Problem("Missing stop write failure")
        } catch let error as StopPersistenceFailure {
            failure = error
        }
        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }

        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try await send(.project(.start, nil, ["app"]), to: daemon)
        let successor = try #require(await runtime.current)
        _ = try await Controller.withMutations([member]) { slots in
            await #expect(throws: Problem.self) {
                try await member.completeStop(.failure(failure), using: slots.permit(for: member))
            }
        }
        try #require(await successor.code == nil)
        try #require(await member.state == .running)
        try #require(member.availability.available(in: nil) == record.id)
        try #require(try files.load()?.manuallyStopped == false)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private func failStopWrites(in files: ContainerFiles) throws {
        try files.db.update {
            try $0.execute(
                """
                CREATE TRIGGER fail_stop BEFORE INSERT ON records
                WHEN NEW.namespace='stops' BEGIN SELECT RAISE(ABORT,'stop fault'); END
                """
            )
        }
    }

    @Test(arguments: [false, true])
    func unsavedGroupSurvivesANarrowerFailure(afterRestart: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/unsavedStop/\(afterRestart)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        try await send(.project(.up, ["app": fixture.offline, "web": web], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        if afterRestart {
            await guest.rejectStop(true)
            let rejected = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
            try #require(rejected.code == 1)
            await guest.rejectStop(false)
        }

        let files = try app
        let record = try #require(try files.load())
        let revision = try #require(try files.db.read { try $0.get(files.index)?.commandRevision })
        await dependent.rejectStop(true)
        try failStopWrites(in: files)
        for targets: [String] in [[], ["app"]] {
            let failed = await daemon.handle(fixture.request(.project(.stop, nil, targets)))
            try #require(failed.code == 1 && failed.stderr.contains("stop fault"))
            try #require(await guest.code == nil)
        }
        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }
        let key = ReconciliationTarget.container(fixture.owner, record.id)
        _ = await daemon.review(key)
        try #require(await guest.code == nil)
        try #require(try files.pendingStop(for: record) == nil)

        await dependent.rejectStop(false)
        let member = try await daemon.workspace("demo").existing("web")
        let disk = try #require(await member.containerID)
        _ = await daemon.review(.container(member.owner, disk))
        _ = await daemon.review(key)
        try #require(await dependent.code == 0)
        try #require(await guest.code == 0)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try files.db.read { try $0.get(files.index)?.commandRevision } == revision + 1)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func failedSecondStopKeepsAcceptedGroup(dependent: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/previousStop/\(dependent)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        var specs = ["app": fixture.offline]
        if dependent {
            specs["web"] = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        }
        try await send(.project(.up, specs, []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let blocker = await runtime.guests[Owner(project: "demo", service: "web")] ?? guest
        await blocker.rejectStop(true)
        let first = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(first.code == 1)
        let files = try app
        let record = try #require(try files.load())
        let original = try #require(try files.pendingStop(for: record))
        let revision = try #require(try files.db.read { try $0.get(files.index)?.commandRevision })

        try failStopWrites(in: files)
        let second = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(second.code == 1 && second.stderr.contains("stop fault"))
        try #require(try files.pendingStop(for: record) == original)
        try #require(await guest.code == nil)
        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }

        let key = ReconciliationTarget.container(fixture.owner, record.id)
        if dependent {
            _ = await daemon.review(key)
            try #require(await guest.code == nil)
            try #require(try files.pendingStop(for: record) == original)
        }
        await blocker.rejectStop(false)
        for _ in 0..<3 {
            clock.advance(by: .seconds(60))
            for work in await daemon.discoverWork(.durable) { _ = await daemon.review(work) }
        }
        try #require(await guest.code == 0)
        try #require(await blocker.code == 0)
        try #require(try files.pendingStop(for: record) == nil)
        try #require(try files.db.read { try $0.get(files.index)?.commandRevision } == revision)
        try #require(await runtime.launchRequests == specs.count)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.stop, .down])
    func projectSurveyCannotOvertakeGroupStop(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/execution/reviewOrder/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = StopReviewPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let web = Spec(image: fixture.image, command: ["serve"], dependsOn: ["app"])
        let up = ServiceCommand.project(.up, ["app": fixture.connected, "web": web], [])
        try await send(up, to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let dependent = try #require(await runtime.guests[Owner(project: "demo", service: "web")])
        await guest.rejectStop(true)
        let single = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(single.code == 1)
        await guest.rejectStop(false)
        await dependent.rejectStop(true)
        let group = ServiceCommand.project(action, nil, [])
        let failed = await daemon.handle(fixture.request(group))
        try #require(failed.code != 0)
        try #require(await guest.code == nil)

        await peer.interruptNextSurvey()
        let retry = await daemon.handle(fixture.request(up))
        try #require(await peer.losses == 1)
        try #require(retry.code != 0)
        try #require(await dependent.code == nil)
        try #require(await guest.code == nil)
        try #require(await runtime.launchRequests == 2)

        await dependent.rejectStop(false)
        try await send(group, to: daemon)
        try #require(await dependent.code == 0)
        try #require(await guest.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    /// Rediscovery can run between recording an interrupt and handing the
    /// group to StopMember. It cannot consume an unexamined retirement.
    @Test func interruptionStillNeedsItsVMReview() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/stopBeforeDelivery"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let project = await daemon.workspace("demo")
        let member = try await project.existing("app")
        let guest = try #require(await runtime.current)
        let files = try app
        let record = try #require(try files.load())
        await guest.exit(7)
        try await waitFor("policy admission") { await member.restartDeadline != nil }
        try #require(await !member.hasGuest)

        let interruption = try #require(try await project.interruptRestart(["app"]))
        let saved = try interruption.result.get()
        try #require(try files.pendingStopGroup(for: record)?.group == saved.group)
        try await member.rearmPendingWork(for: record.id)
        #expect(try files.pendingStopGroup(for: record)?.group == saved.group)
        try await Controller.withMutations([member]) { slots in
            try await member.completeStop(.success(saved), using: slots.permit(for: member))
        }
        try #require(try files.pendingStopGroup(for: record) == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopReviewOwnsOnlyTheObservedService() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/stopReviewClaim"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let project = await daemon.workspace("demo")
        let member = try await project.existing("app")
        let record = try #require(try app.load())
        let guest = try #require(await runtime.current)
        _ = try #require(try await project.interruptRestart(["app"]))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await guest.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in release.stream {}
        }
        let review = Task {
            defer { entered.continuation.finish() }
            _ = await daemon.review(.container(member.owner, record.id))
        }
        for await _ in entered.stream {}
        #expect(await daemon.isBusy(.observing(member.owner)))
        #expect(await !daemon.isBusy(.observing(Owner(project: "demo", service: "worker"))))
        release.continuation.finish()
        await review.value
        try #require(await !daemon.isBusy(.observing(member.owner)))
        try #require(await guest.code == 0)
        try #require(try app.pendingStopGroup(for: record) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
