import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test func obligationDisconnectSurvivesAdmissionDeadline() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/foreground deadline"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let io = SessionIO { _, _ in }
        defer { io.disconnect() }
        let stream = try await foreground(fixture.offline, daemon: daemon, runtime: runtime, io: io)
        let original = try #require(await runtime.current)
        await runtime.pauseNextLaunch()
        let spec = ProjectSpec(name: "demo", services: ["app": fixture.offline, "b": fixture.offline])
        let overlapping = Task { await daemon.handle(fixture.request(.up(spec, selected: [], build: false))) }
        try await runtime.waitForLaunch()
        io.disconnect()
        do {
            try await waitFor("stop accepted before the conflict clears") {
                try app.load()?.manuallyStopped == true
            }
            clock.advance(by: .seconds(31))
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        try #require(await overlapping.value.code != 0)
        _ = await stream.value
        try await waitFor("retired after deadline") { await original.code == 0 }
        try #require(try app.load()?.manuallyStopped == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func obligationStopIsAvailableDuringIsolation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/isolated stop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        let local = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec, "local": local], []), to: first)
        try await first.shutdown()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.denyReservations(true)
        try await next.restore(StartupCleanup.run(in: home))
        let guest = try #require(await runtime.guests[Owner(project: "demo", service: "local")])
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        let file = try ContainerFiles(home: home, project: "demo", service: "local")
        let config = try file.directory.appendingPathComponent("config.json")
        let original = try Data(contentsOf: config)
        try Data().write(to: config)
        await peer.denyReservations(false)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        try #require(await next.isolation["demo"]?.permitted == ["app"])
        try await send(.project(.stop, nil, ["local"]), to: next)
        try #require(await guest.code == 0)
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(await next.handle(fixture.request(.project(.start, nil, ["local"]))).code != 0)
        try original.write(to: config)
        try #require(try file.load()?.manuallyStopped == true)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func obligationCompletesInterruptedWithdrawal() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/withdraw after stop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        for name in ["stdout.log", "stderr.log"] {
            try Data().write(to: app.directory.appendingPathComponent(name))
        }
        await runtime.interruptNextLaunch(rejectStop: true)
        try #require(await daemon.handle(fixture.request(.project(.start, nil, ["app"]))).code != 0)
        let guest = try #require(await runtime.incompleteGuest)
        await guest.rejectStop(false)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        try #require(try await LogSource.canFinishFollowing([LogSource(controller: member)]))
        _ = try await member.openLogs()
        try #require(await daemon.reconcile(.project("demo")).code == 0)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func obligationRetryAfterEmptyStore() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/empty store"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let db = home.appendingPathComponent("metadata.db")
        let backup = home.appendingPathComponent("saved.db")
        try FileManager.default.moveItem(at: db, to: backup)
        clock.advance(by: .milliseconds(100))
        try await clock.waitForAlarm(in: .milliseconds(100))
        try #require(await runtime.launchRequests == 1)
        try FileManager.default.removeItem(at: db)
        try FileManager.default.moveItem(at: backup, to: db)
        clock.advance(by: .milliseconds(100))
        try await waitFor("single dispatch after recovery") { await runtime.launchRequests == 2 }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func obligationRepairWithOldNIC(hasSurvivor: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/old NIC/survivor=\(hasSurvivor)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        var specs = ["app": fixture.offline, "broken": fixture.connected]
        if hasSurvivor { specs["worker"] = fixture.offline }
        try await send(.project(.up, specs, []), to: first)
        await first.beginShutdown()
        let a = try app.directory.appendingPathComponent("config.json")
        let b = try ContainerFiles(home: home, project: "demo", service: "broken").directory
            .appendingPathComponent("config.json")
        let oldA = try Data(contentsOf: a)
        let oldB = try Data(contentsOf: b)
        let owner = Owner(project: "demo", service: "broken")
        let binding = try #require(try await peer.perform(.inspect).bindings[owner])
        try Data().write(to: a)
        try Data().write(to: b)
        let fresh = FakeRuntime(networkService: peer)
        let next = Daemon(home: home, runtime: fresh, catalog: await first.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        try oldA.write(to: a)
        if hasSurvivor { try oldB.write(to: b) }
        try await send(.project(.start, nil, ["app"]), to: next)
        try #require(await fresh.launchRequests == 1)
        if !hasSurvivor {
            try #require(try await peer.perform(.inspect).bindings[owner] == binding)
            try #require(await next.isolation["demo"]?.permitted == ["app"])
            try oldB.write(to: b)
        }
        try await send(.project(.down, nil, []), to: next)
        let after = try await peer.perform(.inspect)
        try #require(after.leases.isEmpty && after.bindings.isEmpty)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: ["missing", "mismatch", "budget"])
    func obligationCorruptHistoryIsLocal(_ damage: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/history/\(damage)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec, "worker": worker], []), to: first)
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await first.beginShutdown()
        let files = try app
        let id = try #require(try files.load()?.id)
        let prior = try files.restartHistory(id)
        let timer = ContinuousClock()
        let exit = try #require(prior.lastExit?.generation)
        let ticket = RestartTicket(container: id, exit: exit, deadline: timer.now)
        let input = try files.launchFixture(.retry(ticket))
        try files.db.update { rows in
            var value = try #require(try rows.get(files.index))
            switch damage {
            case "budget":
                value.history = try JSONDecoder().decode(
                    RestartHistory.self,
                    from: Data(#"{"attempts":-1,"cancelled":false}"#.utf8)
                )
            case "missing": value.launchGeneration = nil
            default: value.launchGeneration = UUID()
            }
            try rows.write(files.index, JSONEncoder().encode(value))
        }
        try #require(throws: (any Error).self) { try files.restartHistory(id) }
        try #require(throws: (any Error).self) {
            _ = try LaunchScope().reserve(input, attempt: UUID(), clock: timer, command: nil, store: files)
        }
        let fresh = FakeRuntime()
        let next = Daemon(home: home, runtime: fresh, catalog: await first.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.isolation["demo"]?.permitted == ["worker"])
        try #require(await fresh.launchRequests == 1)
        try #require(await fresh.guests[fixture.owner] == nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func obligationParticipantMismatch() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/participant mismatch"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime, clock: ManualClock())
        let fault = try WriteInterruption(projectOperationIn: home, removing: true)
        let result = await first.handle(fixture.request(.project(.up, ["app": fixture.offline], [])))
        try fault.remove()
        try #require(result.code == 2)
        let files = try app
        try files.db.update { rows in
            var op = try #require(try rows.get(files.operation))
            op.participants = ["dummy"]
            try rows.write(files.operation, JSONEncoder().encode(op))
        }
        try #require(throws: Problem.self) { try files.pendingOperations() }
        let restart = await first.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(restart.code != 0)
        try #require(await runtime.launchRequests == 1)
        await first.beginShutdown()
        try trial.finish(.passed)
    }
}
