import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import TestModel
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Test func resourceConflictsAreSymmetricAndScopedToTheirOwner() {
    func claim(
        _ service: String,
        in project: String = "demo",
        kind: ServiceAccess.Kind = .execution,
        dependencies: Set<String> = [],
        ports: Set<String> = []
    ) -> Resource {
        .services(
            project,
            ServiceAccess(kind: kind, targets: [service], dependencies: dependencies, ports: ports)
        )
    }

    let web = claim("web", dependencies: ["db"], ports: ["127.0.0.1:8080"])
    let conflicting: [Resource] = [
        .project("demo"), claim("web"), claim("db", kind: .stop(OperationID())),
        claim("frontend", dependencies: ["web"]), claim("db", kind: .declaration),
        claim("worker", in: "other", ports: ["127.0.0.1:8080"]),
    ]
    let independent: [Resource] = [
        .images, .project("other"), claim("web", in: "other"),
        claim("db", in: "other"), claim("worker", dependencies: ["db"]), claim("worker", kind: .declaration),
    ]
    for other in conflicting + independent {
        #expect(web.conflicts(with: other) == conflicting.contains(other))
        #expect(other.conflicts(with: web) == conflicting.contains(other))
    }
}


extension RecoveryContractTests {
    func runConcurrentWriters(declarationFirst: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        let specs = ["app": connected, "worker": offline]
        _ = try await project.run(.up, specs: specs, selected: ["worker"])
        let up = request(.project(.up, specs, ["app"]))
        let restart = request(.project(.restart, nil, ["worker"]))
        await runtime.pauseNextLaunch()
        let first = Task { await daemon.handle(declarationFirst ? up : restart) }
        try await runtime.waitForLaunch()
        trace.mark("first writer paused")
        // Leave the first factory suspended until the second caller actually
        // returns. Polling the same SQLite file competes with the writer.
        let returned = AsyncStream<Void>.makeStream()
        let second = Task {
            defer { returned.continuation.finish() }
            return await daemon.handle(declarationFirst ? restart : up)
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(15))
            returned.continuation.yield()
        }
        var timedOut = false
        for await _ in returned.stream {
            timedOut = true
            break
        }
        watchdog.cancel()
        let file = try ContainerFiles(home: home, project: "demo", service: "worker")
        let pending = Result { try file.pendingOperations() }
        let launches = await runtime.launches
        await runtime.resumeLaunch()
        let outstanding = try pending.get()
        let firstStillPending =
            outstanding.count == 1 && (outstanding[0].localTargets == nil) == declarationFirst
        trace.check(
            "second committed",
            expected: true,
            actual: !timedOut && launches == 2 && firstStillPending
        )
        trace.mark("both writers resumed")
        trace.check("first exit code", expected: 0, actual: Int(await first.value.code))
        trace.check("second exit code", expected: 0, actual: Int(await second.value.code))
        trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
        let state = try await runtime.networks.perform(.inspect)
        trace.check("attached", expected: true, actual: state.bindings[owner] != nil)
        let recovery = await daemon.reconcile(.project("demo"))
        trace.check("recovery", expected: 0, actual: Int(recovery.code))
        trace.check("launches", expected: 3, actual: await runtime.launches)
        try await daemon.shutdown()
    }

    @Test func sharingRequiresTheSameEffectAndArguments() {
        let spec = ProjectSpec(name: owner.project, services: ["app": connected])
        let other = ProjectSpec(name: owner.project, services: ["app": offline])
        func key(_ command: Request.Command) -> SharedRequests.Key? {
            SharedRequests.Key(request(command))
        }

        let up = key(.up(spec, selected: ["app"], build: false))
        #expect(up != nil)
        #expect(up != key(.up(other, selected: ["app"], build: false)))
        #expect(up != key(.up(spec, selected: [], build: false)))
        #expect(key(.down([], .local)) != key(.down([], .all)))
        #expect(key(.up(spec, selected: [], build: true)) == nil)
        #expect(key(.foregroundUp(spec, selected: [], build: false)) == nil)
        #expect(key(.project(.restart, nil, ["app"])) == nil)
    }

    @Test func selectedUpDoesNotDelayUnrelatedStop() async throws {
        try await RecordedScenario.incident(.stopDuringUnrelatedUp).verify()
    }

    func runIsolatedStop(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        let specs = ["app": connected, "worker": offline]
        _ = try await project.run(.up, specs: specs, selected: ["worker"])
        let worker = try #require(await runtime.current)
        await runtime.pauseNextLaunch()
        let up = Task { await daemon.handle(request(.project(.up, specs, ["app"]))) }
        try await runtime.waitForLaunch()
        let stop = Task { await daemon.handle(request(.project(.stop, nil, ["worker"]))) }
        let limit = ContinuousClock.now + .seconds(3)
        while await worker.code == nil && ContinuousClock.now < limit { await Task.yield() }
        let stoppedBeforeReply = await worker.code
        await runtime.resumeLaunch()
        trace.mark("paused")
        trace.check("worker stopped", expected: true, actual: stoppedBeforeReply == 0)
        trace.mark("resumed")
        trace.check("up", expected: 0, actual: Int(await up.value.code))
        trace.check("stop", expected: 0, actual: Int(await stop.value.code))
        trace.check("running", expected: true, actual: try await project.existing("app").state == .running)
        try await daemon.shutdown()
    }

    @Test(arguments: [Action.start, .restart, .stop])
    func independentServiceCanFinishDuringRestart(_ action: Action) async throws {
        try await RecordedScenario.independent(action).verify()
    }

    func runIndependent(_ action: Action, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["a": connected, "b": connected], selected: [])
        if action == .start { _ = try await workspace.run(.stop, selected: ["b"]) }

        await runtime.pauseNextLaunch()
        let first = Task { await daemon.handle(request(.project(.restart, nil, ["a"]))) }
        try await runtime.waitForLaunch()
        trace.mark("a-restart-paused")
        let second = Task { await daemon.handle(request(.project(action, nil, ["b"]))) }

        let expected: State = action == .stop ? .stopped : .running
        let target = try await workspace.existing("b")
        let limit = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < limit {
            let status = await target.status
            let count = await runtime.launches
            if status.state == expected && (action != .restart || count == 3) { break }
            await Task.yield()
        }
        let observed = await target.state
        let attempts = await runtime.launches
        await runtime.resumeLaunch()
        let one = await first.value
        let two = await second.value
        trace.check("b reached target", expected: true, actual: observed == expected)
        trace.check("launches", expected: action == .stop ? 2 : 3, actual: attempts)

        trace.mark("a-restart-resumed")
        trace.check("a exit code", expected: 0, actual: Int(one.code))
        trace.check("b exit code", expected: 0, actual: Int(two.code))
        let unfinished = try ContainerFiles.unfinishedProjects(in: home)
        trace.check("unfinished projects", expected: 0, actual: unfinished.count)
        try await daemon.shutdown()
    }
}

private actor RequestFixture {
    private var shared = SharedRequests()
    private var tasks = [UUID]()
    private var subscribers = 0

    func submit(_ request: Request, id: UUID) async throws -> Output {
        let key = try #require(SharedRequests.Key(request))
        return await withCheckedContinuation { continuation in
            shared.register(request, key: key, client: id, continuation: continuation) { flight in
                tasks.append(flight)
                return Task {}
            }
            subscribers += 1
        }
    }

    func waitForClients(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while subscribers != count {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
    }

    func cancel(_ id: UUID) { shared.cancel(id) }
    func complete() -> Int {
        for (index, task) in tasks.enumerated() {
            shared.finish(task, result: Output(code: 2, stderr: "failure-\(index)"))
        }
        return tasks.count
    }
}

extension RecoveryContractTests {
    @Test(arguments: [Action.up, .start, .stop, .down])
    func equivalentRequestsShareFailures(action: Action) async throws {
        try await RecordedScenario.shared(action).verify()
    }

    func runShared(_ action: Action, trace: inout RecordedTrace) async throws {
        let fixture = RequestFixture()
        let specs = action == .up ? ["a": connected, "b": offline] : nil
        let first = request(.project(action, specs, ["a", "b"]))
        let duplicate = request(.project(action, specs, ["b", "a"]))
        async let one = fixture.submit(first, id: UUID())
        async let two = fixture.submit(duplicate, id: UUID())
        try await fixture.waitForClients(2)
        trace.mark("deliver shared failure")
        trace.check("executions", expected: 1, actual: await fixture.complete())
        let results = try await [one, two]
        for (index, result) in results.enumerated() {
            trace.mark("subscriber-\(index)")
            trace.check("exit code", expected: 2, actual: Int(result.code))
            trace.check("original diagnostic", expected: true, actual: result.stderr == "failure-0")
        }
    }

    @Test func cancelledSubscriberLeavesOtherWaitersAttached() async throws {
        try await RecordedScenario.incident(.subscriberCancellation).verify()
    }

    func runCancelledSubscriber(trace: inout RecordedTrace) async throws {
        let fixture = RequestFixture()
        let start = request(.project(.start, nil, ["app"]))
        let first = UUID()
        async let one = fixture.submit(start, id: first)
        async let two = fixture.submit(start, id: UUID())
        try await fixture.waitForClients(2)
        await fixture.cancel(first)
        trace.mark("cancel")
        trace.check("exit code", expected: 1, actual: Int(try await one.code))
        trace.mark("deliver")
        trace.check("executions", expected: 1, actual: await fixture.complete())
        trace.check("shared", expected: true, actual: try await two.stderr == "failure-0")
    }

    @Test func interveningMutationSeparatesIdenticalRequests() async throws {
        try await RecordedScenario.incident(.interveningMutation).verify()
    }

    func runIntervening(trace: inout RecordedTrace) async throws {
        let fixture = RequestFixture()
        let stop = request(.project(.stop, nil, ["app"]))
        let start = request(.project(.start, nil, ["app"]))
        async let first = fixture.submit(stop, id: UUID())
        try await fixture.waitForClients(1)
        async let second = fixture.submit(start, id: UUID())
        try await fixture.waitForClients(2)
        async let third = fixture.submit(stop, id: UUID())
        try await fixture.waitForClients(3)
        trace.mark("deliver")
        trace.check("executions", expected: 3, actual: await fixture.complete())
        let results = try await [first, second, third]
        let separate = results.map(\.stderr) == ["failure-0", "failure-1", "failure-2"]
        trace.check("separate", expected: true, actual: separate)
    }

    @Test(arguments: [false, true])
    func overlappingLocalOperationsRecoverIndependently(cold: Bool) async throws {
        try await RecordedScenario.incident(cold ? .coldParallel : .warmParallel).verify()
    }

    func runParallel(cold: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let initial = try await setup(runtime)
        let project = await initial.workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "b": offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        if cold { try await initial.shutdown() }

        let a = try ContainerFiles(home: home, project: "demo", service: "a")
        let b = try ContainerFiles(home: home, project: "demo", service: "b")
        let first = try #require(try a.load())
        let second = try #require(try b.load())
        let left = ["a": first.id]
        let right = ["b": second.id]
        let firstChange = NetworkChange(project: "demo", requests: [:])
        let secondChange = NetworkChange(project: "demo", requests: [:])
        _ = try a.begin(firstChange, deleting: [:], declaration: nil, restarting: left, localTargets: left)
        _ = try b.begin(secondChange, deleting: [:], declaration: nil, localTargets: right)
        try b.decide(secondChange.id, activating: [], leases: [:], declaration: nil)
        trace.mark("interrupt")
        trace.check("transactions", expected: 2, actual: try a.pendingOperations().count)
        trace.check("first committed", expected: false, actual: try a.committed(firstChange.id))
        trace.check("second committed", expected: true, actual: try b.committed(secondChange.id))
        try #require(throws: Problem.self) {
            try a.begin(
                NetworkChange(project: "demo", requests: [:]),
                deleting: [:],
                declaration: nil,
                localTargets: left
            )
        }
        let daemon = cold ? Daemon(home: home, runtime: runtime, catalog: await initial.catalog) : initial
        if cold { try await daemon.restore(StartupCleanup.run(in: home)) }
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let result = await daemon.reconcile(.project("demo"))
            let workspace = await daemon.workspace("demo")
            trace.check("exit code", expected: 0, actual: Int(result.code))
            trace.check("pending", expected: 0, actual: try a.pendingOperations().count)
            trace.check("launches", expected: 3, actual: await runtime.launchRequests)
            trace.check(
                "a running",
                expected: true,
                actual: try await workspace.existing("a").state == .running
            )
            trace.check(
                "b stopped",
                expected: true,
                actual: try await workspace.existing("b").state == .stopped
            )
        }
        try await daemon.shutdown()
    }
}


extension LifecycleRegressionTests {
    @Test func unrelatedProjectCanUseImagesDuringVMDispatch() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/imageClaim"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let create = Request.Command.project(.up, ["app": fixture.offline], [])
        let first = fixture.request(create)
        let independent = Request(project: "independent", service: "", command: create)

        await runtime.pauseNextLaunch()
        let pending = Task { await daemon.handle(first) }
        try await runtime.waitForLaunch()
        do {
            try await waitFor("catalog release after unpack") { await !daemon.isBusy(.images) }
            let result = await daemon.handle(independent)
            try #require(result.code == 0, "\(result.stderr)")
            try #require(await runtime.launchRequests == 2)
            // The original completion must not release the successor's claim.
            try #require(await daemon.enter(.images))
            await runtime.resumeLaunch()
            try #require(await pending.value.code == 0)
            try #require(await daemon.isBusy(.images))
            await daemon.leave(.images)
        } catch {
            await runtime.resumeLaunch()
            _ = await pending.value
            throw error
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
