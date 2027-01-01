import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import Synchronization
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test func reevaluateRejectedExplicitRestart() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/restart refused"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let io = SessionIO { _, _ in }
        defer { io.disconnect() }
        let stream = try await foreground(fixture.offline, daemon: daemon, runtime: runtime, io: io)
        let completed = Mutex(false)
        let observer = Task {
            _ = await stream.value
            completed.withLock { $0 = true }
        }
        await runtime.rejectLaunch(true)
        let restart = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(restart.code == 1)
        let controller = try await daemon.workspace("demo").existing("app")
        try #require(try app.pendingOperations().isEmpty)
        try #require(await controller.state == .stopped)
        let logs = [LogSource(controller: controller)]
        // The foreground reader competes for the same mutation slot. Check
        // the owner's first verdict and both outcomes of the nonblocking poll.
        try await Controller.withMutations([controller]) { slots in
            try #require(try await controller.canFinishFollowing(using: slots.permit(for: controller)))
            try #require(try await !LogSource.canFinishFollowing(logs))
        }
        try await waitFor("log reader can finish") { try await LogSource.canFinishFollowing(logs) }
        _ = try await controller.openLogs()
        try await waitFor("end of the original session") { completed.withLock { $0 } }
        await observer.value
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func reevaluateFailedDispatchWrite() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/restart before dispatch"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let io = SessionIO { _, _ in }
        defer { io.disconnect() }
        let stream = try await foreground(fixture.offline, daemon: daemon, runtime: runtime, io: io)
        let result = Mutex<Int32?>(nil)
        let observer = Task {
            let code = await stream.value
            result.withLock { $0 = code }
        }
        try app.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER no_dispatch BEFORE INSERT ON records
                WHEN NEW.namespace='containers/demo' AND
                  json_type(CAST(NEW.value AS TEXT),'$.restart.dispatched') IS NOT NULL
                BEGIN SELECT RAISE(ABORT,'dispatch not recorded'); END
                """
            )
        }
        let restart = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(restart.code != 0 && restart.stderr.contains("dispatch not recorded"))
        try await waitFor("pending restart cancelled by foreground cleanup") { result.withLock { $0 != nil } }
        await observer.value
        try #require(result.withLock { $0 != 0 })
        try #require(try app.load()?.manuallyStopped == true)
        try #require(await runtime.launchRequests == 2)
        let controller = try await daemon.workspace("demo").existing("app")
        _ = try await controller.openLogs()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true], [false, true])
    func reevaluateDisconnectedDuringMetadataOutage(missing: Bool, shutdown: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/reassessment/emergency disconnect/missing=\(missing)",
            "boundary/executed/obligation/stop pending/\(missing)/shutdown=\(shutdown)",
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let marker = Data("log reader attached\n".utf8)
        let attached = Mutex(false)
        let io = SessionIO { data, _ in
            if data == marker { attached.withLock { $0 = true } }
        }
        let stream = try await foreground(fixture.offline, daemon: daemon, runtime: runtime, io: io)
        let guest = try #require(await runtime.current)
        // Opening the log verifies storage. Start the outage only after that
        // read has finished so it cannot recreate the database during setup.
        try marker.write(to: app.directory.appendingPathComponent("stdout.log"))
        try await waitFor("log reader attachment") { attached.withLock { $0 } }
        let db = home.appendingPathComponent("metadata.db")
        let backup = home.appendingPathComponent("saved.db")
        try FileManager.default.moveItem(at: db, to: backup)
        if !missing { try FileManager.default.createDirectory(at: db, withIntermediateDirectories: false) }
        io.disconnect()
        let status = await stream.value
        if FileManager.default.fileExists(atPath: db.path) { try FileManager.default.removeItem(at: db) }
        try FileManager.default.moveItem(at: backup, to: db)
        try #require(status != 0)
        try #require(await guest.code == 0)
        let health = await daemon.handle(fixture.request(.health))
        try #require(health.stdout.contains("save stop intent"))
        try #require(!health.stdout.contains("demo: Healthy"))
        if !shutdown { try await send(.project(.stop, nil, ["app"]), to: daemon) }
        try await daemon.shutdown()
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try app.interruptedStops().isEmpty)
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func observedExitCanRetryOnlyItsOwnRetirement(stopping: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/observedExit/\(stopping)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let guest = try #require(await runtime.current)
        let id = try #require(try app.load()?.id)
        let member = try await daemon.workspace("demo").existing("app")
        let key = ReconciliationTarget.container(fixture.owner, id)
        await guest.rejectStop(true)
        await guest.exit(7)
        try await waitFor("exit without retirement") { await member.state == .failed }
        try #require(await daemon.discoverWork(.memory).contains(key))
        _ = await daemon.review(key)
        try #require(await member.obligations.contains(.retireExited))
        try #require(try app.restartHistory(id).lastExit == nil)
        try #require(await runtime.launchRequests == 1)
        if stopping { _ = await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        await guest.rejectStop(false)
        _ = await daemon.review(key)
        try #require(try app.restartHistory(id).lastExit?.code == 7)
        try #require(await !member.obligations.contains(.retireExited))
        try #require(await runtime.launchRequests == 1)
        clock.advance(by: .milliseconds(100))
        _ = await daemon.review(key)
        _ = await daemon.review(key)
        try #require(await runtime.launchRequests == (stopping ? 1 : 2))
        try #require(await member.state == (stopping ? .stopped : .running))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func withdrawalAfterStoppingRetainsTheAbsenceReview() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/stopAfterWithdrawal"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let file = try app
        let original = try #require(try file.load()?.id)
        try file.db.update {
            try $0.execute(
                """
                CREATE TRIGGER reject_transfer BEFORE INSERT ON retirements
                BEGIN SELECT RAISE(ABORT,'transfer interrupted'); END
                """
            )
        }
        let failed = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try #require(failed.code == 1 && failed.stderr.contains("transfer interrupted"))
        try #require(try file.load()?.manuallyStopped == true)
        try file.db.update { try $0.execute("DROP TRIGGER reject_transfer") }

        for _ in 0..<2 {
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
            try #require(try file.interruptedStops().isEmpty)
            try #require(try file.load()?.id == original)
            try #require(await runtime.launchRequests == 1)
        }
        let health = try await send(.health, to: daemon)
        try #require(!health.stdout.contains("confirm stops"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func reevaluateExitBeforeNextActivation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/retire before activation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let up = Request.Command.project(.up, ["app": fixture.offline], [])
        try await send(up, to: daemon)
        let guest = try #require(await runtime.current)
        let controller = try await daemon.workspace("demo").existing("app")
        await guest.rejectStop(true)
        await guest.exit(7)
        try await waitFor("prior retirement failed") { await controller.state == .failed }
        let status = await daemon.handle(fixture.request(.health))
        try #require(status.stdout.contains("app: confirm VM retirement after exit"), "\(status.stdout)")
        try #require(await runtime.launchRequests == 1)
        await guest.rejectStop(false)

        // Successful activation resets history. Observe the prior receipt
        // while the new VM is still in the factory.
        let files = try app
        let record = try #require(try files.load())
        let generation = try #require(try files.db.read { try $0.get(files.index)?.launchGeneration })
        await runtime.pauseNextLaunch()
        let replacement = Task { try await send(up, to: daemon) }
        try await runtime.waitForLaunch()
        let observed = Result { try files.restartHistory(record.id).lastExit }
        await runtime.resumeLaunch()
        _ = try await replacement.value
        let prior = try #require(try observed.get())
        try #require(prior.generation == generation && prior.code == 7)
        try #require(await runtime.launchRequests == 2)
        try #require(await controller.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func reevaluateSessionProtection(changeCopy: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/live ranges/copy=\(changeCopy)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let definition = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [fixture.lan]
        )
        try await send(.up(definition, selected: [], build: false), to: first)
        try await first.shutdown()
        let files = try app
        let store = NetworkReservationStore(files)
        let collision = NetworkConfig(name: "lan", subnet: "192.168.77.0/24")
        let changed = NetworkReservations([:], unattached: [collision])
        if changeCopy {
            try files.db.update { rows in
                var metadata = try #require(try rows.get(files.projectKey))
                metadata.inventory?.reservations = changed
                try rows.put(files.projectKey, metadata)
            }
        } else {
            try store.save(changed)
        }

        let runtime = FakeRuntime(networkService: peer)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        let expected = try store.protectedSubnets()
        try #require(expected.count == 2)
        try #require(await peer.reserved == expected)
        let auto = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "auto"))]
        )
        let other = ProjectSpec(name: "other", services: ["auto": auto])
        let command = Request(project: "other", service: "", command: .up(other, selected: [], build: false))
        try #require(await next.handle(command).code != 0)
        try #require(await runtime.launchRequests == 0)
        try await send(.project(.down, nil, []), to: next)
        try #require(await peer.reserved.isEmpty)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func reevaluateOneRepairedSibling() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/individual repair"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        let dependent = Spec(image: fixture.image, command: ["run"], dependsOn: ["broken"])
        let specs = [
            "app": fixture.offline, "broken": fixture.offline, "dependent": dependent, "worker": worker,
        ]
        try await send(.project(.up, specs, []), to: first)
        try await first.shutdown()
        let a = try app.directory.appendingPathComponent("config.json")
        let b = try ContainerFiles(home: home, project: "demo", service: "broken").directory
            .appendingPathComponent("config.json")
        let saved = try Data(contentsOf: a)
        try Data().write(to: a)
        try Data().write(to: b)
        let runtime = FakeRuntime()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 1)
        try saved.write(to: a)
        try await send(.project(.start, nil, ["app"]), to: next)
        try #require(await next.handle(fixture.request(.project(.start, nil, ["dependent"]))).code != 0)
        try #require(await next.isolation["demo"]?.permitted == ["app", "worker"])
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func reevaluateLocalizedCommitAfterTimerExhaustion() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/local confirmation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline, "broken": fixture.offline], []), to: first)
        try await first.shutdown()
        let broken = try ContainerFiles(home: home, project: "demo", service: "broken")
        try Data().write(to: broken.directory.appendingPathComponent("config.json"))
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try app.db.update {
            try $0.execute(
                """
                CREATE TRIGGER interrupt_local BEFORE DELETE ON records
                WHEN OLD.namespace='operations' BEGIN SELECT RAISE(ABORT,'lost local completion'); END
                """
            )
        }
        let start = Request.Command.project(.start, nil, ["app"])
        try #require(await next.handle(fixture.request(start)).code == 2)
        let operation = try #require(try app.pendingOperation())
        try #require(operation.committed && operation.localTargets?["app"] != nil)
        let timers = await next.confirmations
        try #require(!timers.isEmpty)
        for delay in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(delay))
            clock.advance(by: .seconds(delay))
        }
        try await next.waitForConfirmations(Set(timers.keys))
        try app.db.update { try $0.execute("DROP TRIGGER interrupt_local") }
        try await send(start, to: next)
        try #require(try app.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 1)
        try #require(await next.isolated["demo"] != nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func reevaluatePendingAbortWithLogFailure() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/abort with log"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer), clock: ManualClock())
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        let specs = ["app": fixture.connected, "broken": fixture.offline, "worker": worker]
        try await send(.project(.up, specs, []), to: first)
        try await send(.project(.stop, nil, ["broken"]), to: first)
        await peer.interrupt(.lostPrepare)
        try #require(await first.handle(fixture.request(.project(.down, nil, ["app"]))).code != 0)
        try #require(try app.pendingOperations().isEmpty)
        try #require(try app.pendingAbort() != nil)
        await first.beginShutdown()
        let broken = try ContainerFiles(home: home, project: "demo", service: "broken")
        try broken.checkpointLogs(#require(try broken.load()))
        try Data("replacement".utf8).write(
            to: broken.directory.appendingPathComponent("stderr.log"),
            options: .atomic
        )
        await peer.interrupt(nil)
        let fresh = FakeRuntime(networkService: peer)
        let next = Daemon(home: home, runtime: fresh, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try app.pendingAbort() == nil)
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(try ContainerFiles.hasUnpublishedLogs(in: home))
        try #require(try await next.workspace("demo").existing("worker").state == .running)
        try #require(await fresh.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func reevaluateHostDeadlineAfterSiblingDamage() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/host retry"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec, "local": fixture.offline], []), to: first)
        try await first.shutdown()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.denyReservations(true)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        let local = try ContainerFiles(home: home, project: "demo", service: "local")
        try Data().write(to: local.directory.appendingPathComponent("config.json"))
        await peer.denyReservations(false)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(await runtime.launchRequests == 1)
        try #require(await next.isolation["demo"]?.permitted == ["app"])
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
