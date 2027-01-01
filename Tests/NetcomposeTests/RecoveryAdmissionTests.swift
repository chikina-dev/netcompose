import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

actor AdmissionPeer: NetworkService {
    enum Fault { case none, offline, busy, define, afterLive, prolonged, transfer, observe }
    private(set) var manager = FakeRuntime().networks
    func replaceService() { manager = FakeRuntime().networks }
    var fault = Fault.none
    private(set) var lostDefinitions = 0
    var missing = false
    func set(_ value: Fault) {
        // After-live faults start at the next activation in this recovery cycle.
        missing = false
        fault = value
    }
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch (command, fault) {
        case (.advance, .transfer):
            _ = try await manager.perform(command)
            fault = .observe
            throw Problem("advance applied")
        case (.inspect, .observe):
            fault = .none
            throw Problem("observation lost")
        case (_, .offline): throw Problem("offline")
        case (.restore(let r), .busy) where !r.isEmpty: throw HostUnavailable("subnet busy")
        case (.acquire, .busy), (.prepare, .busy): throw HostUnavailable("subnet busy")
        case (.define, .define):
            _ = try await manager.perform(command)
            fault = .none
            lostDefinitions += 1
            throw Problem("define response lost")
        case (.activate, .afterLive), (.activate, .prolonged):
            missing = true
        case (.inspect, .prolonged) where missing:
            throw Problem("final observation unavailable")
        case (.inspect, .afterLive) where missing:
            missing = false
            fault = .none
            throw Problem("lost final observation")
        default: break
        }
        return try await manager.perform(command)
    }
}

extension RecoveryContractTests {
    enum LaunchRequest: String, CaseIterable, Sendable { case startApp, restartApp, startPeer }
    @Test(arguments: LaunchRequest.allCases, [false, true]) func commandPreflightCannotLaunch(
        _ invocation: LaunchRequest,
        busy: Bool
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial([
            "boundary/executed/preflight/\(invocation.rawValue)/busy=\(busy) -> only command may launch"
        ])
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime, clock: ManualClock())
        _ = try await first.workspace("demo").run(
            .up,
            specs: ["app": connected, "peer": connected],
            selected: []
        )
        await peer.set(.transfer)
        let interrupted = await first.handle(request(.project(.restart, nil, ["app"])))
        try #require(interrupted.code == 1)
        let original = try await first.workspace("demo").existing("app")
        try #require(try await original.pendingRestart() == nil)
        let failed = try #require(interrupted.operationID)
        try #require(try LocalStorage(home: home).result(failed)?.outcomes["app"] == .failed)
        _ = try await first.workspace("demo").run(.stop, selected: ["peer"])

        // Only a separately accepted, still undispatched request may survive
        // replacement of the writer. A failed transfer is already terminal.
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let disk = try #require(await original.containerID)
        let pending = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(
            pending,
            deleting: [:],
            declaration: nil,
            restarting: ["app": disk],
            localTargets: ["app": disk],
            participants: ["app"]
        )
        try #require(try await original.pendingRestart() == .requested(pending.id))
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.set(.offline)
        try await next.restore(StartupCleanup.run(in: home))
        let app = try await next.workspace("demo").existing("app")
        let oldIntent = try await app.pendingRestart()
        let before = await runtime.launchRequests
        await peer.set(busy ? .busy : .none)
        let action: Action = invocation == .restartApp ? .restart : .start
        let target = invocation == .startPeer ? "peer" : "app"
        let result = await next.handle(request(.project(action, nil, [target])))
        let count = await runtime.launchRequests
        let waiting = await next.hostRetries.owners.count
        let oldStatus = await next.handle(request(.status))
        if await next.hostWork != .idle {
            await peer.set(.none)
            try await clock.waitForAlarm(in: .seconds(90))
            clock.advance(by: .seconds(90))
            try await next.waitForHostIdle()
        }
        let total = await runtime.launchRequests
        try #require(oldIntent != nil)
        try #require(result.code == (busy ? 1 : 0), "\(result.stderr)")
        try #require(waiting == 0 && !oldStatus.stdout.contains("restarting"))
        try #require(count == before + (busy ? 0 : 1))
        try #require(total == count)
        let sibling = try await next.workspace("demo").existing("peer")
        try #require(await app.state == (!busy && target == "app" ? .running : .stopped))
        try #require(await sibling.state == (!busy && target == "peer" ? .running : .stopped))
        if target == "app" {
            try #require(try await app.pendingRestart() == nil)
        } else {
            try #require(try await app.pendingRestart() == oldIntent)
            clock.advance(by: .seconds(1))
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func preparationRestoresExclusionsWithoutLaunchingOtherProjects() async throws {
        let trial = try Evidence.Trial(["boundary/executed/preflight/exclusions -> reserve without launching"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let other = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: [Attachment(NetworkConfig(name: "lan", subnet: "10.75.0.0/24"))]
        )
        _ = try await first.workspace("demo").run(.up, specs: ["app": connected], selected: [])
        _ = try await first.workspace("other").run(.up, specs: ["worker": other], selected: [])
        try await first.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        await peer.set(.offline)
        try await next.restore(StartupCleanup.run(in: home))
        await peer.replaceService()
        await peer.set(.none)

        let started = await next.handle(request(.project(.start, nil, ["app"])))
        try #require(started.code == 0, "\(started.stderr)")
        try #require(await peer.manager.reservedSubnets().contains("10.75.0.0/24"))
        let snapshot = try await peer.perform(.inspect)
        try #require(Set(snapshot.leases.keys) == [owner])
        try #require(await runtime.launchRequests == 3)
        try #require(try await next.workspace("other").existing("worker").state == .stopped)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func failedDefinitionRetainsPreviousAllocation(automatic: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/failedDefine/automatic=\(automatic) -> retire prior lease"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()
        let entry = try #require(try await peer.perform(.inspect).registrations[owner])
        let held = try await peer.perform(.acquire(.init(registration: entry)))
        let binding = NetworkBinding(try #require(held.leases[owner]))
        _ = try await peer.perform(.attach(binding))
        _ = try await peer.perform(.activate(binding))
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.set(.define)
        try await next.restore(StartupCleanup.run(in: home))
        let app = try await next.workspace("demo").existing("app")
        try #require(await app.hasPendingRelease)
        try #require(await runtime.launchRequests == 1)
        if automatic {
            try await clock.waitForAlarm(in: .seconds(1))
            clock.advance(by: .seconds(1))
            let limit = ContinuousClock.now + .seconds(5)
            while await app.hasPendingRelease {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
            try #require(try await peer.perform(.inspect).leases.isEmpty)
        }
        let stop = await next.handle(request(.project(.stop, nil, ["app"])))
        let state = try await peer.perform(.inspect)
        let down = await next.handle(request(.project(.down, nil, [])))
        let again = await next.handle(request(.project(.down, nil, [])))
        try #require(stop.code == 0)
        try #require(state.leases.isEmpty && state.bindings.isEmpty)
        try #require(down.code == 0 && again.code == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    enum VerificationFault: String, Sendable, CaseIterable { case oneRead, unavailable, exhausted }

    @Test(arguments: VerificationFault.allCases)
    func handoffSurvivesInterruptedVerification(_ fault: VerificationFault) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/verifyAgain/\(fault.rawValue) -> complete same handoff"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        _ = try await first.workspace("other").run(
            .up,
            specs: ["worker": Spec(image: image, command: ["run"], restart: .always)],
            selected: []
        )
        try await first.shutdown()
        let marker = ShutdownHandoff(home: home)
        try marker.record(.network)
        for cycle in 1...4 {
            let clock = ManualClock()
            let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
            await peer.set(cycle == 4 ? .none : .busy)
            try await next.restore(StartupCleanup.run(in: home))
            if await next.hostWork != .idle {
                try await clock.waitForAlarm(in: .seconds(90))
                switch fault {
                case .oneRead: await peer.set(.afterLive)
                case .unavailable: await peer.set(.prolonged)
                case .exhausted: break
                }
                clock.advance(by: .seconds(90))
                if fault == .exhausted {
                    try await clock.waitForAlarm(in: .seconds(180))
                    clock.advance(by: .seconds(180))
                }
                try await next.waitForHostIdle()
                if cycle == 1 {
                    let saved = try marker.current()
                    try #require((saved == nil) == (fault == .oneRead))
                    _ = await next.handle(request(.health))
                    try #require(try marker.current() == saved)
                }
                await peer.set(.none)
                if fault == .unavailable && cycle == 1 {
                    let launches = await runtime.launchRequests
                    // The outage can also delay publication. First finish that
                    // owner's work, then rediscover the handoff without a command.
                    for _ in 0..<3 {
                        let pending = await next.discoverWork(.durable)
                        if try marker.pending() == nil { break }
                        try #require(pending.contains(.home))
                        for key in pending where key != .home {
                            if let deadline = await next.review(key), deadline > clock.now {
                                clock.advance(by: clock.now.duration(to: deadline))
                                _ = await next.review(key)
                            }
                        }
                        _ = await next.review(.home)
                        try await next.waitForHostIdle()
                    }
                    try #require(try marker.pending() == nil)
                    try #require(await runtime.launchRequests == launches)
                }
                let repaired = await next.handle(request(.project(.start, nil, ["app"])))
                try #require(repaired.code == 0)
                try await next.waitForHostIdle()
            }
            try #require(try marker.pending() == nil)
            try #require(await next.isolated.isEmpty)
            try #require(await runtime.launchRequests == 2 + cycle * 2)
            try await next.shutdown()
        }
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.start, .stop, .down])
    func exhaustedReservationsRemainBlocked(_ action: Action) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/exhausted/\(action.rawValue) -> show and clear blocker"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        for delay in [90, 180] {
            try await clock.waitForAlarm(in: .seconds(delay))
            clock.advance(by: .seconds(delay))
        }
        try await next.waitForHostIdle()
        let health = await next.handle(request(.health))
        try #require(await next.hostRetries.owners.isEmpty)
        try #require(clock.pending == 0)
        try #require(health.stdout.contains("demo: Blocked") && health.stdout.contains("app"))
        try #require(health.stdout.contains("retries exhausted"))
        try #require(health.stdout.contains("pending operations 1,"))
        let savedFile = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try savedFile.load()?.id)
        try #require(health.stdout.contains(id.description))
        try #require(try ServiceHome(home).hasPendingWork())
        try #require(await next.handle(request(.status)).stdout.contains("app\tstopped"))
        try #require(await runtime.launchRequests == 1)
        await peer.set(.none)
        let result = await next.handle(request(.project(action, nil, ["app"])))
        try #require(result.code == 0)
        try #require(await next.handle(request(.health)).stdout.contains("demo: Healthy"))
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
