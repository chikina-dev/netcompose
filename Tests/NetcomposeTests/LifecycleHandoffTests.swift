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

private actor HandoffPeer: NetworkService {
    enum Delivery { case normal, hold, unavailable, disconnected }
    let manager = FakeRuntime().networks
    private var delivery = Delivery.normal
    nonisolated let entered = AsyncStream<Void>.makeStream()
    nonisolated let gate = AsyncStream<Void>.makeStream()

    func set(_ delivery: Delivery) { self.delivery = delivery }

    func reconnect() async throws -> NetworkSnapshot {
        delivery = .normal
        return try await manager.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch (command, delivery) {
        case (_, .disconnected): throw Problem("Network service restarted")
        case (.commit, .unavailable): throw Problem("Commit unavailable")
        case (.commit, .hold):
            entered.continuation.finish()
            for await _ in gate.stream {}
        default: break
        }
        return try await manager.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func handoffLastNetworkMember(offlineSibling: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/last network/sibling=\(offlineSibling)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let auto = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "lan"))]
        )
        var specs = ["app": auto]
        if offlineSibling { specs["b"] = fixture.offline }
        let up = Request.Command.up(ProjectSpec(name: "demo", services: specs), selected: [], build: false)
        try await send(up, to: daemon)
        try await send(.project(.down, nil, ["app"]), to: daemon)
        try await send(.project(.down, nil, []), to: daemon)
        try #require(try await runtime.networks.perform(.inspect).declarations["demo"] == nil)
        try await send(up, to: daemon)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func handoffDisconnectWhileRetiringSibling() async throws {
        try await checkForegroundHandoff(traffic: false)
    }

    @Test func foregroundSubscriptionDuringMetadataTraffic() async throws {
        try await checkForegroundHandoff(traffic: true)
    }

    private func checkForegroundHandoff(traffic: Bool) async throws {
        let rule = traffic ? "competing" : "partial disconnect"
        let trial = try Evidence.Trial(["boundary/executed/handoff/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HandoffPeer()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer))
        let spec = ProjectSpec(name: "demo", services: ["app": fixture.offline, "z": fixture.connected])
        let command = fixture.request(.foregroundUp(spec, selected: [], build: false))
        let (out, selection) =
            if traffic {
                try await MetadataTraffic.during(in: home) { await daemon.foregroundLaunch(command) }
            } else {
                await daemon.foregroundLaunch(command)
            }
        try #require(out.code == 0, "\(out.stderr)")
        let logs = try #require(selection)
        let ids = try #require(out.identities)
        await peer.set(.hold)
        defer { peer.gate.continuation.finish() }
        let down = Task { await daemon.handle(fixture.request(.project(.down, nil, ["z"]))) }
        for await _ in peer.entered.stream {}
        let stop = Task { try await daemon.stopAttached(logs, identities: ids) }
        let member = try await daemon.workspace("demo").existing("app")
        try await waitFor("stop of remaining foreground member") { await member.state == .stopped }
        peer.gate.continuation.finish()
        try await stop.value
        try #require(await down.value.code == 0)
        try #require(try app.load()?.manuallyStopped == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func handoffPendingRange() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/pending range"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HandoffPeer()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: ManualClock())
        let range = "192.168.77.0/24"
        let spec = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [NetworkConfig(name: "lan", subnet: range)]
        )
        await peer.set(.unavailable)
        let pending = await daemon.handle(fixture.request(.up(spec, selected: [], build: false)))
        try #require(pending.code == 2)
        try #require(try app.pendingOperation()?.committed == true)
        await peer.set(.normal)
        try #require(await peer.manager.reservedSubnets().contains(range))
        let auto = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "auto"))]
        )
        let other = ProjectSpec(name: "other", services: ["auto": auto])
        let competing = await daemon.handle(
            Request(project: "other", service: "", command: .up(other, selected: [], build: false))
        )
        try #require(competing.code != 0)
        try #require(try await peer.perform(.inspect).leases[Owner(project: "other", service: "auto")] == nil)
        try #require(await daemon.reconcile(.project("demo")).code == 0)
        try #require(await peer.manager.reservedSubnets().contains(range))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func handoffRejectedRetryEndsForeground() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/failed retry"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let io = SessionIO { _, _ in }
        defer { io.disconnect() }
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        let result = Mutex<Int32?>(nil)
        let observer = Task {
            let code = await stream.value
            result.withLock { $0 = code }
        }
        let first = try #require(await runtime.current)
        await first.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await runtime.rejectLaunch(true)
        clock.advance(by: .milliseconds(100))
        try await waitFor("foreground error after rejected dispatch") { result.withLock { $0 != nil } }
        await observer.value
        try #require(result.withLock { $0 != 0 })
        try #require(await runtime.launchRequests == 3)
        let member = try await daemon.workspace("demo").existing("app")
        _ = try await member.openLogs()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func handoffLocalRetryRequiresReservations() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/local retry reservation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let project = ProjectSpec(name: "demo", services: ["app": spec], unattachedNetworks: [fixture.lan])
        try await send(.up(project, selected: [], build: false), to: daemon)
        let id = try #require(try app.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let store = try NetworkReservationStore(app)
        let previous = try store.load()
        try store.db.update { try $0.write(store.key, Data("broken".utf8)) }
        clock.advance(by: .milliseconds(100))
        try await clock.waitForAlarm(in: .milliseconds(100))
        try #require(await runtime.launchRequests == 1)
        try #require(try app.restartHistory(id).attempts == 0)
        try store.save(previous)
        clock.advance(by: .milliseconds(100))
        try await waitFor("verified restart") { await runtime.launchRequests == 2 }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func handoffConflictingReservationCopies() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/reservation conflict"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let definition = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [fixture.lan]
        )
        try await send(.up(definition, selected: [], build: false), to: daemon)
        let files = try app
        try files.db.update { rows in
            var metadata = try #require(try rows.get(files.projectKey))
            metadata.inventory?.reservations = NetworkReservations()
            try rows.put(files.projectKey, metadata)
        }
        let store = NetworkReservationStore(files)
        try #require(try store.protectedSubnets() == ["10.72.0.0/24"])
        try #require(throws: Problem.self) { try store.load() }
        try await send(.project(.down, nil, []), to: daemon)
        try #require(await runtime.networks.reservedSubnets().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func handoffReplacesExpiredRequestButReusesReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/session receipt"])
        let manager = FakeRuntime().networks
        var admission = NetworkAdmission.pending(nil)
        let initial = try await manager.perform(.inspect)
        let stale = admission.request(for: initial)
        let unrelated = SessionHandoff(instance: initial.instance, previous: initial.session)
        let current = try await manager.perform(.handoff(unrelated))
        await #expect(throws: Problem.self) { try await manager.perform(.handoff(stale)) }
        let retry = admission.request(for: current)
        try #require(retry.previous == current.session && retry != stale)
        let applied = try await manager.perform(.handoff(retry))
        let observed = try await manager.perform(.inspect)
        let replay = admission.request(for: observed)
        try #require(replay == retry)
        try #require(try await manager.perform(.handoff(replay)).session == applied.session)
        try trial.finish(.passed)
    }

    @Test func handoffLocalSelectionReopensDeclarationSession() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/local declaration"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HandoffPeer()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer))
        await peer.set(.disconnected)
        let spec = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [fixture.lan]
        )
        try await send(.up(spec, selected: [], build: false), to: daemon)
        try #require(await peer.manager.reservedSubnets().contains("10.72.0.0/24"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: ["sibling", "missing", "generation"])
    func handoffForegroundProof(_ change: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/foreground/\(change)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        let files = try app
        let other = try ContainerFiles(home: home, project: "demo", service: "b")
        let b = try #require(try other.load())
        let operation = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            participants: ["app"]
        )
        try files.decide(operation.id, activating: [], leases: [:], declaration: nil, foreground: ["app"])
        await daemon.beginShutdown()
        try files.db.update { rows in
            var saved = try #require(try rows.get(files.operation))
            switch change {
            case "sibling": saved.foreground = ["b": b.id]
            case "missing": saved.foreground = nil
            case "generation": saved.foreground = ["app": ContainerID()]
            default: throw Problem("Unexpected change")
            }
            try rows.put(files.operation, saved)
        }
        let next = Daemon(home: home, runtime: FakeRuntime(), catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try other.load()?.manuallyStopped == false)
        try #require(await next.isolated["demo"] != nil)
        try #require(throws: Problem.self) { try files.pendingOperations() }
        try #require(try files.db.read { try $0.get(files.operation)?.change.id } == operation.id)
        await next.beginShutdown()
        try trial.finish(.passed)
    }

    enum PartitionFailure: String, CaseIterable, Sendable {
        case damagedConfig, damagedConnected, replacedLog, replacedLogDuringRemoval
    }

    @Test(arguments: PartitionFailure.allCases)
    func handoffReclassifiesAfterSharedWork(_ failure: PartitionFailure) async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/partition/\(failure.rawValue)"])
        let logFailure = failure == .replacedLog || failure == .replacedLogDuringRemoval
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        let specs = [
            "app": fixture.connected, "worker": worker,
            "broken": failure == .damagedConnected ? fixture.connected : fixture.offline,
        ]
        try await send(.project(.up, specs, []), to: first)
        let broken = try ContainerFiles(home: home, project: "demo", service: "broken")
        let file = try broken.directory.appendingPathComponent(logFailure ? "stderr.log" : "config.json")
        let backup = file.appendingPathExtension("original")
        if failure == .replacedLog {
            try await first.shutdown()
        } else {
            let guest = try #require(await runtime.guests[fixture.owner])
            await guest.loseDetach()
            let result = await first.handle(fixture.request(.project(.down, nil, ["app"])))
            try #require(result.code != 0)
            try #require(try app.pendingOperation()?.committed == true)
            await first.beginShutdown()
        }

        if logFailure { try broken.checkpointLogs(#require(try broken.load())) }
        try FileManager.default.moveItem(at: file, to: backup)
        try Data().write(to: file)
        let fresh = FakeRuntime(networkService: peer)
        let resumed = ManualClock(wallNow: clock.wallNow.addingTimeInterval(1))
        let next = Daemon(home: home, runtime: fresh, catalog: await first.catalog, clock: resumed)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try app.pendingOperations().isEmpty)
        try #require(await fresh.launchRequests == 1)
        try #require(await next.isolated["demo"] != nil)
        try await send(.project(.start, nil, ["worker"]), to: next)
        let rejected = await next.handle(fixture.request(.project(.start, nil, ["broken"])))
        try #require(rejected.code != 0)
        try #require(await fresh.launchRequests == 1)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        try await send(.project(.start, nil, ["broken"]), to: next)
        try #require(await next.isolated["demo"] == nil)
        try #require(try !ContainerFiles.hasUnpublishedLogs(in: home))
        try #require(await fresh.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
