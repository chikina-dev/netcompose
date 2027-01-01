import Darwin
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.serialized) struct RestartHistoryTests {
    @Test func backoffOnlyResetsAfterTenSeconds() throws {
        let trial = try Evidence.Trial(["boundary/constructed/backoff -> 100ms after ten seconds, cap 30s"])
        var backoff = RestartBackoff()
        let start = ContinuousClock.now

        for expected in [100, 200, 400, 800, 1600, 3200, 6400, 12800, 25600, 30000, 30000] {
            backoff.started(at: start)
            try #require(backoff.delay(after: start + .milliseconds(9999)) == .milliseconds(expected))
        }
        backoff.started(at: start)
        try #require(backoff.delay(after: start + .seconds(10)) == .milliseconds(100))
        backoff.started(at: start)
        try #require(backoff.delay(after: start + .milliseconds(10001)) == .milliseconds(100))
        try trial.finish(.passed)
    }


    @Test func exitCanAuthorizeOnlyOneDurableAttempt() throws {
        let trial = try Evidence.Trial(["boundary/constructed/exit -> consume once, reject stale dispatch"])
        var history = RestartHistory()
        let first = UUID()
        let next = UUID()
        try history.exited(first, code: 1, at: Date())
        try history.dispatch(next, after: first)

        try #require(history.unconsumed == nil)
        try #require(throws: Problem.self) { try history.dispatch(UUID(), after: first) }
        try #require(throws: Problem.self) { try history.exited(first, code: 1, at: Date()) }

        try history.exited(next, code: 7, at: Date())
        try #require(history.attempts == 1)
        try #require(history.unconsumed?.code == 7)
        history.cancel()
        try #require(history.unconsumed == nil)
        try #require(throws: Problem.self) { try history.dispatch(UUID(), after: next) }
        try trial.finish(.passed)
    }


    @Test func aStableGuestResetsDelayButKeepsTheCumulativeLimit() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/retryLimit -> stable guest keeps cumulative attempts"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "job")
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let app = try Controller(files: files, runtime: runtime, clock: clock)
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(2))
        try await app.apply(.up, spec: spec)
        let id = try #require(files.load()?.id)

        for count in 1...2 {
            let vm = try #require(await runtime.current)
            if count == 2 { clock.advance(by: .seconds(10)) }
            await vm.exit(1)
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
            try await waitUntil {
                guard await runtime.launches == count + 1 else { return false }
                return await app.state == .running
            }
            let history = try files.restartHistory(id)
            try #require(history.attempts == count)
            try #require(history.unconsumed == nil)
            try #require(history.dispatched != nil)
        }

        let final = try #require(await runtime.current)
        await final.exit(7)
        try await waitUntil { await app.lastExit == 7 }
        try #require(await !app.status.restartPending)
        try #require(try files.restartHistory(id).attempts == 2)

        let reopened = try Controller(files: files, runtime: runtime, clock: clock)
        try await reopened.restoreFixture()
        try #require(await runtime.launches == 3)
        try #require(await reopened.lastExit == 7)
        try await reopened.apply(.start)
        try #require(try files.restartHistory(id).attempts == 0)
        try await reopened.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: RestartPolicy.examples())
    func coldStartAllocatesOnlyForEligibleOwners(policy: RestartPolicy) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/coldStart/\(policy.text) -> preserve stopped reservations"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let link = Attachment(NetworkConfig(name: "lan", subnet: "10.1.0.0/24"), ip: "10.1.0.5")
        let spec = Spec(image: "app", command: ["run"], restart: policy, networks: [link])
        let first = try Controller(files: files, runtime: runtime)
        try await first.apply(.up, spec: spec)
        try await first.apply(.stop)
        try await first.shutdown()

        let restored = FakeRuntime()
        let workspace = Workspace(project: "demo", home: home, runtime: restored, launches: LaunchScope())
        let plan = try await workspace.planRestoration([files])
        _ = try await ResourceInventory.reconcile([plan], networks: restored.networks, mode: .startup)

        let expected = policy == .always ? 1 : 0
        let state = try await restored.networkService.perform(.inspect)
        try #require(state.leases.count == expected)
        try #require(await restored.launches == expected)
        try await workspace.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [Action.start, .up])
    func failedExplicitLaunchReinstatesOnlyAnAbortedUp(_ action: Action) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/rollbackRetry/\(action.rawValue) -> restore only for aborted up"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "worker")
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let worker = try Controller(files: files, runtime: runtime, clock: clock)
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(1))
        try await worker.apply(.up, spec: spec)
        let vm = try #require(await runtime.current)
        await vm.exit(3)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await runtime.rejectLaunch(true)
        try await #require(throws: Problem.self) { try await worker.apply(action, spec: spec) }
        await runtime.rejectLaunch(false)

        let id = try #require(try files.load()?.id)
        let history = try files.restartHistory(id)
        try #require((history.unconsumed != nil) == (action == .up))
        try #require(await worker.status.restartPending == (action == .up))
        clock.advance(by: .seconds(1))
        if action == .up {
            try await waitUntil { await runtime.launches == 2 }
            try #require(try files.restartHistory(id).attempts == 1)
        }
        try await worker.shutdown()
        try #require(await runtime.launchRequests == (action == .up ? 3 : 2))
        try trial.finish(.passed)
    }


    @Test func mixedUpOnlyResetsTheServiceItStarts() async throws {
        let trial = try Evidence.Trial(["boundary/executed/mixedUp -> preserve running retry history"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let workspace = Workspace(
            project: "demo",
            home: home,
            runtime: runtime,
            launches: LaunchScope(),
            clock: clock
        )
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(2))
        let specs = ["a": spec, "b": spec]
        _ = try await workspace.run(.up, specs: specs, selected: [])
        let a = try ContainerFiles(home: home, project: "demo", service: "a")
        let b = try ContainerFiles(home: home, project: "demo", service: "b")
        let first = try #require(try a.load()?.id)
        let second = try #require(try b.load()?.id)
        for (offset, service) in ["a", "b"].enumerated() {
            let guest = try #require(await runtime.guests[Owner(project: "demo", service: service)])
            await guest.exit(1)
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
            try await waitUntil { await runtime.launches == offset + 3 }
        }
        _ = try await workspace.run(.stop, selected: ["b"])
        let original = try a.restartHistory(first)
        try #require(original.attempts == 1)
        try #require(try b.restartHistory(second).attempts == 1)
        _ = try await workspace.run(.up, specs: specs, selected: [])
        try #require(try a.restartHistory(first) == original)
        try #require(try b.restartHistory(second).attempts == 0)
        try #require(await runtime.launches == 5)
        try await workspace.shutdown()
        try trial.finish(.passed)
    }


    @Test func sameDeadlineCanBeCancelledForOneOwner() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/scheduler -> same deadline, independent cancellation"
        ])
        let clock = ManualClock()
        let tasks = TaskScope()
        let deadline = clock.now + .seconds(1)
        let (events, delivery) = AsyncStream<ReconciliationTarget>.makeStream()
        let scheduler = ReconciliationScheduler(
            clock: clock,
            tasks: tasks,
            discover: { _ in [] },
            inspect: { target in
                delivery.yield(target)
                return nil
            }
        )
        let first = ReconciliationTarget.retirement(.sample())
        let second = ReconciliationTarget.retirement(.sample())
        await scheduler.request(first, at: deadline)
        await scheduler.request(second, at: deadline)
        try await clock.waitForAlarm(in: .seconds(1))
        try #require(clock.pending == 1)
        await scheduler.replace(first, at: nil)
        clock.advance(by: .seconds(1))
        var iterator = events.makeAsyncIterator()
        let result = await iterator.next()
        try #require(result == second)
        await tasks.drain()
        delivery.finish()
        let extra = await iterator.next()
        try #require(extra == nil)
        try #require(clock.pending == 0)
        try trial.finish(.passed)
    }


    enum Cut: String, Codable, CaseIterable {
        case scheduled, recorded, sent, cancelled
    }

    @Test(arguments: Cut.allCases)
    func remainingAttemptSurvivesProcessDeath(_ cut: Cut) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/automaticCrash/\(cut.rawValue) -> consume each exit at most once"
        ])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "worker")
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(3))
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let record = try files.activatedFixture(pending)

        var history = RestartHistory()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        try history.exited(first, code: 1, at: Date())
        try history.dispatch(second, after: first)
        try history.exited(second, code: 1, at: Date())
        try history.dispatch(third, after: second)
        try history.exited(third, code: 2, at: Date())
        try files.db.update { rows in
            var saved = try #require(try rows.get(files.index))
            saved.launchGeneration = third
            saved.history = history
            try rows.recordRetryWindow(history, for: record.id)
            try rows.put(files.index, saved)
        }

        let location = home
        let witness = home.appendingPathComponent("writer")
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, cut = cut as Cut] in
            let store = try ContainerFiles(home: location, project: "demo", service: "worker")
            guard let saved = try store.load() else { throw Problem("Missing retry owner") }
            let prior = try store.restartHistory(saved.id)
            var deliveryOwner: LaunchDelivery?
            defer { withExtendedLifetime(deliveryOwner) {} }
            switch cut {
            case .scheduled: break
            case .recorded:
                guard let exit = prior.unconsumed else { throw Problem("Missing exit") }
                let timer = ContinuousClock()
                let ticket = RestartTicket(container: saved.id, exit: exit.generation, deadline: timer.now)
                let reservation = try LaunchScope().reserve(
                    store.launchFixture(.retry(ticket)),
                    attempt: UUID(),
                    clock: timer,
                    command: nil,
                    store: store
                )
                deliveryOwner = reservation.delivery
            case .sent:
                let engine = FakeRuntime()
                let timer = ManualClock()
                let project = Workspace(
                    project: "demo",
                    home: location,
                    runtime: engine,
                    launches: LaunchScope(),
                    clock: timer
                )
                await engine.pauseNextLaunch()
                let restoration = try await project.planRestoration([store])
                _ = try await ResourceInventory.reconcile(
                    [restoration],
                    networks: engine.networks,
                    mode: .startup
                )
                try await timer.waitForAlarm(in: .milliseconds(100))
                timer.advance(by: .milliseconds(100))
                try await engine.waitForLaunch()
                guard await engine.launchRequests == 1 else { throw Problem("Missing automatic dispatch") }
            case .cancelled:
                let member = try Controller(files: store, runtime: FakeRuntime())
                try await member.shutdown()
            }
            try terminateWriter(at: cut.rawValue, witness: location.appendingPathComponent("writer"))
        }
        try #require(try String(contentsOf: witness, encoding: .utf8) == cut.rawValue)

        let workspace = Workspace(
            project: "demo",
            home: home,
            runtime: runtime,
            launches: LaunchScope(),
            clock: clock
        )
        let plan = try await workspace.planRestoration([files])
        _ = try await ResourceInventory.reconcile([plan], networks: runtime.networks, mode: .startup)
        if cut == .scheduled {
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
            try await waitUntil { await runtime.launches == 1 }
        }
        try #require(await runtime.launchRequests == (cut == .scheduled ? 1 : 0))
        let result = try files.restartHistory(record.id)
        try #require(result.attempts == (cut == .cancelled ? 2 : 3))
        try #require(result.unconsumed == nil)
        try #require(result.lastExit?.code == 2)
        try await workspace.shutdown()
        try trial.finish(.passed)
    }


    @Test(.timeLimit(.minutes(1)), arguments: [RecoveryScenario.Timing.before, .after])
    func failedAttemptWritePreventsDispatch(_ timing: RecoveryScenario.Timing) async throws {
        let trial = try Evidence.Trial(["boundary/executed/retryWrite/\(timing) -> no launch on failed save"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "worker")
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let deliveries = AsyncStream<RestartTicket>.makeStream()
        defer { deliveries.continuation.finish() }
        var completed = deliveries.stream.makeAsyncIterator()
        let member = try Controller(
            files: files,
            runtime: runtime,
            clock: clock,
            delivery: { owner, ticket in
                await FixtureDeadlines.admit(owner, ticket: ticket, home: home)
                deliveries.continuation.yield(ticket)
            }
        )
        try await member.apply(.up, spec: Spec(image: "app", command: ["run"], restart: .onFailure(1)))
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let fault = try WriteInterruption(in: home, retryAttempt: timing)
        clock.advance(by: .milliseconds(100))
        let first = try #require(await completed.next())
        try #require(fault.observed(await member.failure ?? ""))
        try fault.remove()
        let id = try #require(try files.load()?.id)
        let history = try files.restartHistory(id)
        try #require(history.attempts == 0 && history.unconsumed?.code == 1)
        try #require(await runtime.launchRequests == 1)
        try await member.confirmDecision(transaction: nil, confirmation: nil, removing: nil, foreground: nil)
        try await member.confirmDecision(transaction: nil, confirmation: nil, removing: nil, foreground: nil)
        try #require(await runtime.launchRequests == 1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let retried = try #require(await completed.next())
        try #require(first.container == retried.container && first.exit == retried.exit)
        try #require(await member.state == .running)
        try #require(await runtime.launchRequests == 2)
        try #require(try files.restartHistory(id).attempts == 1)
        try #require(await member.state == .running)
        try await member.shutdown()
        try trial.finish(.passed)
    }


    private func waitUntil(_ done: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await done()) {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
    }
}
