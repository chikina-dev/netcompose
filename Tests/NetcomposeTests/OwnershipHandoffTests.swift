import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Session
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

actor PausedSurvey: NetworkService {
    let manager = FakeRuntime().networks
    private var armed = false
    private(set) var deliveries = 0
    private var gate: CheckedContinuation<Void, Never>?

    private var failRead = false

    func pauseNextRead(failing: Bool = false) {
        armed = true
        failRead = failing
    }
    var paused: Bool { gate != nil }

    func resume() {
        gate?.resume()
        gate = nil
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        let observed = try await manager.perform(.inspect)
        if armed {
            armed = false
            await withCheckedContinuation { gate = $0 }
            if failRead { throw Problem("Interrupted survey") }
        }
        return observed
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        deliveries += 1
        return try await manager.perform(command)
    }
}


extension RecoveryContractTests {
    @Test func stopSupersedesAnEarlierSurvey() async throws {
        let trial = try Evidence.Trial(["boundary/executed/earlyStop -> revoke before admission"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime)
        let spec = ProjectSpec(name: "demo", services: ["app": connected])
        let up = request(.up(spec, selected: ["app"], build: false))
        try #require(await daemon.handle(up).code == 0)
        await peer.pauseNextRead()
        let earlier = Task { await daemon.handle(up) }
        let limit = ContinuousClock.now + .seconds(4)
        while await !peer.paused {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        let result = await daemon.handle(request(.project(.stop, nil, ["app"])))
        await peer.resume()
        try #require(result.code == 0)
        try #require(await earlier.value.code != 0)
        try #require(await runtime.launchRequests == 1)
        try #require(await daemon.handle(up).code == 0)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func retryAfterTemporaryHistoryFailure(exitWrite: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/historyRetry/exit=\(exitWrite) -> consume one attempt after repair"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let app = Spec(image: image, command: ["run"], restart: .onFailure(1))
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": app], selected: [])
        let guest = try #require(await runtime.current)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let id = try #require(try files.load()?.id)
        if !exitWrite {
            await guest.exit(7)
            try await clock.waitForAlarm(in: .milliseconds(100))
        }

        let fault = try WriteInterruption(restartHistoryIn: home, service: "app")
        if exitWrite { await guest.exit(7) } else { clock.advance(by: .milliseconds(100)) }
        try await clock.waitForAlarm(in: .milliseconds(100))
        try #require(try files.restartHistory(id).attempts == 0)
        try #require(await runtime.launchRequests == 1)
        try fault.remove()

        clock.advance(by: .milliseconds(100))
        if exitWrite {
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
        }
        let limit = ContinuousClock.now + .seconds(5)
        while await runtime.launchRequests != 2 {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        try #require(try files.restartHistory(id).attempts == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func partialDownKeepsCommittedSiblings(moved: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/partialDown/moved=\(moved) -> retire only the removed member"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let worker = Spec(image: image, command: ["run"], restart: .always)
        _ = try await first.workspace("demo").run(
            .up,
            specs: ["app": offline, "worker": worker],
            selected: []
        )
        try await first.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(change, deleting: ["app": record.id], declaration: nil)
        try files.recordStops([record])
        let controller = try Controller(files: files, runtime: runtime)
        let stopped = try await controller.stoppedTarget(for: change.id)
        try files.decide(change.id, stopped: [stopped], activating: [], leases: [:], declaration: nil)
        try files.simulateCompletion(change.id)
        if moved {
            let journal = RetirementJournal(home: home)
            _ = try journal.move(#require(try journal.pending().first))
        }
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try files.load() == nil)
        try #require(try await next.workspace("demo").existing("worker").state == .running)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test func reservationDamageDoesNotPreventFullDown() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/invalidReservations -> protect ranges and allow full down"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let worker = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: [
                Attachment(NetworkConfig(name: "net", subnet: "10.74.0.0/24"))
            ]
        )
        let automatic = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace("demo").run(.up, specs: ["app": automatic], selected: [])
        _ = try await first.workspace("other").run(.up, specs: ["worker": worker], selected: [])
        try await first.shutdown()
        let store = try NetworkReservationStore(home: home, project: "demo")
        try store.db.update { try $0.write(store.key, Data("broken".utf8)) }
        let fresh = FakeRuntime()
        let daemon = Daemon(home: home, runtime: fresh, catalog: await first.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))

        try #require(try ServiceHome(home).hasPendingWork())
        try #require(await fresh.networks.reservedSubnets().contains("10.72.0.0/24"))
        try #require(try await daemon.workspace("other").existing("worker").state == .running)
        try #require(await daemon.handle(request(.project(.start, nil, ["app"]))).code != 0)
        try #require(await daemon.handle(request(.project(.down, nil, ["app"]))).code != 0)
        try #require(await fresh.launchRequests == 1)
        let down = await daemon.handle(request(.project(.down, nil, [])))
        try #require(down.code == 0, "\(down.stderr)")
        try #require(await !fresh.networks.reservedSubnets().contains("10.72.0.0/24"))
        try #require(await fresh.networks.reservedSubnets().contains("10.74.0.0/24"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func isolatedWorkerRetiresThePreviousSession() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/partialColdStart -> detach the verified sibling before acquisition"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let worker = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace("demo").run(
            .up,
            specs: ["app": offline, "worker": worker],
            selected: []
        )
        let owner = Owner(project: "demo", service: "worker")
        let guest = try #require(await runtime.guests[owner])
        await peer.interrupt(.offline)
        try? await first.shutdown()
        await peer.interrupt(nil)
        try #require(await guest.code != nil)
        let old = try #require(try await runtime.networkService.perform(.inspect).bindings[owner])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try Data().write(to: files.directory.appendingPathComponent("config.json"))

        let replacement = FakeRuntime(networkService: runtime.networkService)
        let coldClock = ManualClock()
        coldClock.advance(by: .seconds(1))
        let daemon = Daemon(home: home, runtime: replacement, catalog: await first.catalog, clock: coldClock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let state = try await runtime.networkService.perform(.inspect)
        let binding = try #require(state.bindings[owner])
        try #require(binding != old)
        try #require(state.isActive(binding))
        try #require(await replacement.launchRequests == 1)
        try #require(try await daemon.workspace("demo").existing("worker").state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func classificationOrderCannotWidenIsolation(legacy: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/classification/legacy=\(legacy) -> preserve independent services"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await setup(FakeRuntime())
        _ = try await first.workspace("demo").run(
            .up,
            specs: ["app": offline, "worker": offline],
            selected: []
        )
        _ = try await first.workspace("other").run(.up, specs: ["log": offline], selected: [])
        try await first.shutdown()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try files.db.update { try $0.write(files.index, Data()) }
        let other = try ContainerFiles(home: home, project: "other", service: "log")
        if legacy {
            try FileManager.default.createDirectory(at: files.parent, withIntermediateDirectories: true)
        } else {
            try other.checkpointLogs(other.load()!)
        }
        for project in ["demo", "other", "demo"] {
            _ = try StartupCleanup.discover(in: home, project: project)
            let partition = try #require(try StoragePartition.inspect(in: home, project: "demo"))
            try #require(partition.blocked == ["app"])
            try #require(partition.available.map(\.service) == ["worker"])
        }
        try #require(try !ContainerFiles.hasUnpublishedLogs(in: home))
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func repairBeforeFirstPublicCommand(foreground: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/repairFirst/foreground=\(foreground) -> reconcile before command"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let specs = ["app": offline, "worker": offline]
        _ = try await first.workspace("demo").run(.up, specs: specs, selected: [])
        try await first.shutdown()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let config = try files.directory.appendingPathComponent("config.json")
        let backup = try Data(contentsOf: config)
        try Data().write(to: config)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.isolated["demo"] != nil)
        try backup.write(to: config)
        if foreground {
            let io = SessionIO { _, _ in }
            let command = request(
                .foregroundUp(ProjectSpec(name: "demo", services: specs), selected: [], build: false)
            )
            let task = Task { await next.endpoint.streams.stream(command, io: io) }
            defer { io.disconnect() }
            let limit = ContinuousClock.now + .seconds(5)
            while await runtime.launchRequests < 4 {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
            while await next.isBusy(.project("demo")) {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
            io.disconnect()
            _ = await task.value
            try #require(try files.load()?.manuallyStopped == true)
        } else {
            let down = await next.handle(request(.project(.down, nil, ["worker"])))
            try #require(down.code == 0, "\(down.stderr)")
            try #require(try files.load() != nil)
        }
        try #require(await next.isolated["demo"] == nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
