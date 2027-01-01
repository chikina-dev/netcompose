import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor HoldAcquire: NetworkService {
    let manager = FakeRuntime().networks
    var blocked = true
    func unblock() { blocked = false }
    var held: NetworkAcquisition?
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .acquire(let r):
            held = r
            throw Problem("request delayed")
        case .advance where blocked:
            throw Problem("invalidation not delivered")
        default:
            return try await manager.perform(command)
        }
    }
    func deliver() async throws {
        let request = try #require(held)
        _ = try await manager.perform(.acquire(request))
    }
}

extension RecoveryContractTests {
    @Test func stopTracksUndeliveredAcquisition() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/delayedAcquire -> stop retains cleanup until fencing"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = HoldAcquire()
        let runtime = FakeRuntime(networkService: net)
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(start.code == 1)
        try #require(stop.code == 2)
        let health = await daemon.handle(request(.health))
        try #require(health.stdout.contains("demo: Pending"))
        try #require(try await workspace.existing("app").state == .stopped)
        try #require(try await net.perform(.inspect).leases.isEmpty)
        await net.unblock()
        let confirmed = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(confirmed.code == 0)
        try await #require(throws: Problem.self) { try await net.deliver() }
        try #require(try await net.perform(.inspect).leases.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func coldDetachRetiresLeaseBeforeNameReuse() async throws {
        let trial = try Evidence.Trial(["boundary/executed/coldDetach -> no lease survives recreation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await setup(runtime)
        let first = await old.workspace(owner.project)
        _ = try await first.run(.up, specs: ["app": connected], selected: [])
        try await old.shutdown()
        let state = try await runtime.networks.perform(.inspect)
        let reg = try #require(state.registrations[owner])
        let acquired = try await runtime.networks.perform(.acquire(.init(registration: reg)))
        let allocation = try #require(acquired.leases[owner])
        let binding = NetworkBinding(allocation)
        try await runtime.networks.perform(.attach(binding))
        try await runtime.networks.perform(.activate(binding))
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let after = try await runtime.networks.perform(.inspect)
        try #require(after.bindings.isEmpty)
        try #require(after.leases[owner] == nil)
        let down = await next.handle(request(.project(.down, nil, [])))
        try #require(down.code == 0)
        let again = await next.handle(request(.project(.up, ["app": connected], [])))
        try #require(again.code == 0)
        let current = try await runtime.networks.perform(.inspect)
        let replacement = try #require(current.leases[owner]?.registration)
        try #require(replacement.identity != reg.identity)
        let restart = await next.handle(request(.project(.restart, nil, ["app"])))
        try #require(restart.code == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func skippedRestartLeavesNoAllocation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/restartDependency -> no orphan after down"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        let specs = [
            "app": Spec(image: image, command: ["run"], networks: [Attachment(lan)], dependsOn: ["db"]),
            "db": offline,
        ]
        _ = try await workspace.run(.up, specs: specs, selected: [])
        _ = try await workspace.run(.stop, selected: ["app"])
        let db = try #require(await runtime.guests[Owner(project: owner.project, service: "db")])
        await db.rejectStop(true)
        let r = await daemon.handle(request(.project(.restart, nil, [])))
        let app = try await workspace.existing("app")
        let state = try await runtime.networks.perform(.inspect)
        try #require(r.code == 1)
        try #require(state.leases[owner] == nil)
        try #require(await app.currentLease() == nil)
        try #require(try await app.pendingRestart() == nil)
        await db.rejectStop(false)
        let stop = await daemon.handle(request(.project(.stop, nil, [])))
        let down = await daemon.handle(request(.project(.down, nil, [])))
        let final = try await runtime.networks.perform(.inspect)
        try #require(stop.code == 0)
        try #require(down.code == 0)
        try #require(final.leases.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func startupCompletesHandoffWithoutAdditionalEvents() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/startupHandoff -> repeated startup without extra events"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        _ = try await old.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        for _ in 1...4 {
            let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog)
            try await next.restore(StartupCleanup.run(in: home))
            let ps = await next.handle(request(.status))
            try #require(try handoff.pending() == nil)
            try #require(ps.stdout.contains("running"))
            try await next.shutdown()
        }
        try trial.finish(.passed)
    }

    @Test func unavailableObservationDoesNotSpendHandoffAttempts() async throws {
        let trial = try Evidence.Trial(["boundary/executed/observation -> preserve handoff budget"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let initial = try await setup(runtime)
        try await initial.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        let original = try #require(try handoff.current())
        await peer.interrupt(.offline)
        for _ in 1...4 {
            let daemon = Daemon(home: home, runtime: runtime, catalog: await initial.catalog)
            try await daemon.restore(StartupCleanup.run(in: home))
            try #require(try handoff.current() == original)
        }
        await peer.interrupt(nil)
        let daemon = Daemon(home: home, runtime: runtime, catalog: await initial.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(try handoff.current() == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func partialRemovalPreservesDueSiblingRetry() async throws {
        let trial = try Evidence.Trial(["boundary/executed/partialRemoval -> deliver sibling retry once"])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: net)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        await net.interrupt(.commit)
        let spec = Spec(image: image, command: ["run"], restart: .onFailure(1), networks: connected.networks)
        let r = await daemon.handle(request(.project(.up, ["app": spec, "peer": connected], [])))
        try #require(r.code == 2)
        let app = try await daemon.workspace(owner.project).existing("app")
        let guest = try #require(await runtime.guests[owner])
        await guest.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let deadline = ContinuousClock.now + .seconds(2)
        while await app.hasRestartDeadline && ContinuousClock.now < deadline { await Task.yield() }
        try await Controller.withMutations([app]) { _ in }
        await net.interrupt(nil)
        let down = await daemon.handle(request(.project(.down, nil, ["peer"])))
        try #require(down.code == 0)
        let remaining = await daemon.confirmations
        clock.advance(by: .seconds(60))
        try await daemon.waitForConfirmations(Set(remaining.keys))
        let limit = ContinuousClock.now + .seconds(2)
        while await runtime.launchRequests < 3 && ContinuousClock.now < limit { await Task.yield() }
        try #require(await runtime.launchRequests == 3)
        try await Controller.withMutations([app]) { _ in }
        try #require(await app.state == .running)
        try #require(try await net.perform(.inspect).bindings.keys.map(\.service) == ["app"])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
