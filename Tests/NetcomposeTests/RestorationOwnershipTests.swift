import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

actor RestorationPeer: NetworkService {
    let manager = FakeRuntime().networks
    enum Cut {
        case busy, pause, pauseReply, restoreLost, restoreLate, advance, inspect, off, release, detach
    }
    private var cut: Cut?
    private(set) var requests = 0
    var waiter: CheckedContinuation<Void, Never>?
    func paused() -> Bool { waiter != nil }
    func unblock() {
        waiter?.resume()
        waiter = nil
    }
    var delayed: (NetworkCommand, Generation)?
    func block(_ kind: Cut?) { cut = kind }
    func deliver() async throws -> NetworkSnapshot {
        let (command, session) = try #require(delayed)
        return try await manager.receive(command, session: session)
    }
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .restore(let batch) = command { requests += batch.count }
        switch (command, cut) {
        case (.restore(let req), .busy) where !req.isEmpty:
            throw HostUnavailable("initially unavailable")
        case (.restore(let req), .pause) where !req.isEmpty:
            cut = nil
            await withCheckedContinuation { waiter = $0 }
            return try await manager.perform(command)
        case (.restore(let req), .pauseReply) where !req.isEmpty:
            cut = nil
            let result = try await manager.perform(command)
            await withCheckedContinuation { waiter = $0 }
            return result
        case (_, .off): throw Problem("offline")
        case (.restore(let requests), .restoreLate) where !requests.isEmpty:
            delayed = (command, try await manager.perform(.inspect).session)
            cut = nil
            throw Problem("delayed")
        case (.restore(let requests), .restoreLost) where !requests.isEmpty:
            _ = try await manager.perform(command)
            cut = nil
            throw Problem("reply lost")
        case (.advance, .advance):
            _ = try await manager.perform(command)
            cut = .inspect
            throw Problem("transfer lost")
        case (.inspect, .inspect), (.release, .release):
            cut = nil
            throw Problem("reply lost")
        case (.detach, .detach): throw Problem("lost detach")
        default: return try await manager.perform(command)
        }
    }
}

extension RecoveryContractTests {
    @Test(arguments: [false, true]) func restorationFencesLostAllocation(late: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/restoreLoss/\(late) -> recover ownership"])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()
        await net.block(late ? .restoreLate : .restoreLost)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let stop = await next.handle(request(.project(.stop, nil, ["app"])))
        let before = try await net.perform(.inspect)
        if late {
            let delayed = try await net.deliver()
            try #require(delayed.issues[owner] != nil)
        }
        let after = try await net.perform(.inspect)
        let health = await next.handle(request(.health))
        let down = await next.handle(request(.project(.down, nil, [])))
        try #require(stop.code == 0)
        try #require(before.leases.isEmpty && after.leases.isEmpty)
        try #require(!health.stdout.contains("Blocked"))
        try #require(down.code == 0)
        if late {
            let repeated = try await net.deliver()
            try #require(repeated.leases.isEmpty)
            try #require(await net.manager.reservedSubnets().isEmpty)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopAfterLostTransfer() async throws {
        let trial = try Evidence.Trial(["boundary/executed/transferLossStop -> recover ownership"])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        let before = try await net.perform(.inspect)
        await net.block(.advance)
        let fail = await daemon.handle(request(.project(.restart, nil, ["app"])))
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        let after = try await net.perform(.inspect)
        let down = await daemon.handle(request(.project(.down, nil, [])))
        try #require(before.leases[owner] != nil && fail.code == 1)
        try #require(stop.code == 0 && after.leases.isEmpty)
        try #require(down.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func reopenWithOldBinding(retryBeforeCrash: Bool) async throws {
        let rule =
            retryBeforeCrash
            ? "boundary/executed/splitOwnership -> retain proof across a failed release retry"
            : "boundary/executed/splitOwnership -> recover ownership"
        let trial = try Evidence.Trial([rule])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        await net.block(.detach)
        let fail = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try #require(fail.code == 1)
        try await clock.waitForAlarm(in: .seconds(1))
        if retryBeforeCrash {
            clock.advance(by: .seconds(1))
            try await clock.waitForAlarm(in: .seconds(3))
        }

        // A crashed process cannot run another cleanup timer against the
        // same journal while the new daemon is reading the transfer proof.
        await daemon.beginShutdown()
        let launches = await daemon.launches
        try await launches.close().drain().verifyOwner(launches)
        clock.advance(by: .seconds(60))
        let after = try await net.perform(.inspect)
        let old = try #require(after.bindings[owner])
        let current = try #require(after.leases[owner])
        try #require(old.lease.id == current.id && old.lease != current)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let record = try #require(try files.load())
        let pending = try #require(try files.pendingNetworkRelease(record.id))
        try #require(pending.attempts == (retryBeforeCrash ? 1 : 0))
        try #require(pending.provesRetirement(of: old, on: current))

        await net.block(nil)
        let next = Daemon(
            home: home,
            runtime: FakeRuntime(networkService: net),
            catalog: await daemon.catalog
        )
        try await next.restore(StartupCleanup.run(in: home))
        let health = await next.handle(request(.health))
        let down = await next.handle(request(.project(.down, nil, [])))
        let second = await next.handle(request(.project(.down, nil, [])))
        try #require(!health.stdout.contains("Quarantined"), "\(health.stdout)")
        try #require(down.code == 0)
        try #require(second.code == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func downAfterColdOutage() async throws {
        let trial = try Evidence.Trial(["boundary/executed/coldRemoval -> recover ownership"])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        try await daemon.shutdown()
        let state = try await net.perform(.inspect)
        let registration = try #require(state.registrations[owner])
        let acquired = try await net.perform(.acquire(.init(registration: registration)))
        let binding = NetworkBinding(try #require(acquired.leases[owner]))
        _ = try await net.perform(.attach(binding))
        _ = try await net.perform(.activate(binding))
        await net.block(.off)
        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        await net.block(nil)
        let down = await next.handle(request(.project(.down, nil, [])))
        let again = await next.handle(request(.project(.down, nil, [])))
        let after = try await net.perform(.inspect)
        try #require(down.code == 0 && after.leases.isEmpty && after.bindings.isEmpty)
        try #require(again.code == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true]) func failedReuseRetainsCleanup(rejectLaunch: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/abandonedReuse/\(rejectLaunch) -> recover ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        await net.block(.release)
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        let app = try await workspace.existing("app")
        let before = await app.hasPendingRelease
        try await clock.waitForAlarm(in: .seconds(1))
        await runtime.rejectLaunch(rejectLaunch)
        let rejected = await daemon.handle(
            request(
                .project(rejectLaunch ? .start : .restart, nil, rejectLaunch ? ["app"] : ["app", "missing"])
            )
        )
        try #require(stop.code == 2 && before && rejected.code == 1)
        if !rejectLaunch {
            try #require(await app.hasPendingRelease)
            let health = await daemon.handle(request(.health))
            try #require(health.stdout.contains("demo: Pending"))
        }
        clock.advance(by: .seconds(1))
        let limit = ContinuousClock.now + .seconds(5)
        while await app.hasPendingRelease {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        try #require(try await net.perform(.inspect).leases.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func invalidPlanBlocksHandoff() async throws {
        let trial = try Evidence.Trial(["boundary/executed/invalidInventory -> recover ownership"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        let store = try NetworkReservationStore(home: home, project: owner.project)
        try store.db.update { try $0.write(store.key, Data("invalid".utf8)) }
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let status = await next.handle(request(.health))
        try #require(status.stdout.contains("Invalid network reservations"))
        try #require(try handoff.pending() != nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func retiredProjectCompletesHandoff() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retiredTarget -> recover ownership"])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let first = try await setup(runtime)
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": connected], selected: [])
        try await first.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.network)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        await net.block(.off)
        try await next.restore(StartupCleanup.run(in: home))
        await net.block(nil)
        let down = await next.handle(request(.project(.down, nil, [])))
        let spec = Spec(image: image, command: ["run"], restart: .always)
        _ = try await next.workspace("other").run(.up, specs: ["worker": spec], selected: [])
        try await next.shutdown()
        try #require(down.code == 0)
        try #require(try ContainerFiles.projects(in: home) == ["other"])
        for i in 1...4 {
            let app = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
            let projects = try StartupCleanup.run(in: home)
            try await app.restore(projects)
            let health = await app.handle(request(.health))
            try #require(!health.stdout.contains("Quarantined"))
            try #require(await runtime.launchRequests == 2 + i)
            try #require(try handoff.pending() == nil)
            try await app.shutdown()
        }
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true], [false, true])
    func stopDuringHostRetry(always: Bool, applied: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRetry/\(always)/\(applied) -> recover ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let first = try await setup(runtime)
        let spec = Spec(
            image: image,
            command: ["run"],
            restart: always ? .always : .unlessStopped,
            networks: connected.networks
        )
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await net.block(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        await net.block(applied ? .pauseReply : .pause)
        clock.advance(by: .seconds(90))
        let limit = ContinuousClock.now + .seconds(3)
        while await !net.paused() {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        // The stop must finish without a response to the earlier restore.
        // Release the injected pause on failure too, so a regression cannot
        // deadlock this test or the rest of the suite.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            Issue.record("Stop waited for the interrupted allocation")
            await net.unblock()
        }
        defer { watchdog.cancel() }
        let stop = await next.handle(request(.project(.stop, nil, ["app"])))
        watchdog.cancel()
        let before = await runtime.launchRequests
        let disk = try ContainerFiles(home: home, project: "demo", service: "app")
        let stopped = try disk.load()?.manuallyStopped
        await net.unblock()
        try await next.waitForHostIdle()
        let state = try await net.perform(.inspect)
        let ps = await next.handle(request(.status))
        let health = await next.handle(request(.health))
        try #require(stop.code == 0 && stopped == true)
        try #require(try disk.load()?.manuallyStopped == true)
        try #require(state.leases.isEmpty && ps.stdout.contains("stopped"))
        try #require(health.stdout.contains("demo: Healthy"))
        try #require(await runtime.launchRequests == before)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func newDaemonSettlesStoppedLeaseBeforePolicyRestore() async throws {
        let trial = try Evidence.Trial(["boundary/executed/cleanupBeforeRestore -> new authorization"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let first = try await setup(runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])

        await peer.block(.release)
        let stop = await first.handle(request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2)
        let original = try #require(try await peer.perform(.inspect).leases[owner])

        await first.beginShutdown()
        let fresh = ManualClock(wallNow: clock.wallNow)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: fresh)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try await peer.perform(.inspect).leases[owner] == original)
        try #require(await runtime.launchRequests == 1)
        try await fresh.waitForAlarm(in: .seconds(1))
        fresh.advance(by: .seconds(1))
        try await next.waitForHostIdle()
        let current = try await peer.perform(.inspect)
        let binding = try #require(current.bindings[owner])
        try #require(current.isActive(binding) && binding.lease.id != original.id)
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: WriteInterruption.AllocationWrite.allCases, [Action.start, .stop, .down])
    func failedAllocationWrite(_ cut: WriteInterruption.AllocationWrite, then action: Action) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/allocationWrite/\(cut.rawValue)/\(action.rawValue) -> recover ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()

        let fault = try WriteInterruption(in: home, allocation: cut)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try fault.remove()

        let member = try await next.workspace("demo").existing("app")
        try #require(await peer.requests == (cut == .request ? 0 : 1))
        try #require(await runtime.launchRequests == 1)
        try #require(await member.currentLease() == nil)
        try #require(try await peer.perform(.inspect).leases[owner] == nil)

        let targets = action == .down ? [] : ["app"]
        for _ in 1...2 {
            let result = await next.handle(request(.project(action, nil, targets)))
            try #require(result.code == 0, "\(result.stderr)")
        }
        try #require(await runtime.launchRequests == (action == .start ? 2 : 1))
        if action != .down {
            let down = await next.handle(request(.project(.down, nil, [])))
            try #require(down.code == 0)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


/// Mirror the sender/receiver order of the XPC boundary while the network
/// implementation retains deterministic control over delivery of the reply.
private actor OrderedRestoration: NetworkService {
    let peer = RestorationPeer()
    private var sender = NetworkDelivery.Sender()
    private(set) var accepted = Set<Owner>()

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let ticket = try sender.begin(for: command)
        defer { sender.finish(ticket) }
        let response = try await peer.perform(command)
        let verified = try sender.verified(response, for: ticket)
        if case .restore(let batch) = command, !batch.isEmpty {
            accepted = Set(verified.leases.keys)
        }
        return verified
    }
}

extension LifecycleRegressionTests {
    @Test func stopRevokesOnlyItsShareOfFinalRestore() async throws {
        let trial = try Evidence.Trial(["boundary/executed/allocation/finalReply"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = OrderedRestoration()
        let runtime = FakeRuntime(networkService: network)
        let prior = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec, "b": spec], []), to: prior)
        try await prior.shutdown()

        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await prior.catalog, clock: clock)
        let peer = network.peer
        await peer.block(.busy)
        try await daemon.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(180))
        await peer.block(.pauseReply)
        clock.advance(by: .seconds(180))
        try await waitFor("last allocation reply") { await peer.paused() }
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        do {
            try await waitFor("stop before reply") { try app.load()?.manuallyStopped == true }
            try await waitFor("cancellation reaches network") {
                try await peer.perform(.inspect).leases[fixture.owner] == nil
            }
        } catch {
            await peer.unblock()
            throw error
        }
        await peer.unblock()
        try #require(await stop.value.code == 0)
        try await daemon.waitForHostIdle()
        try #require(await network.accepted == [Owner(project: "demo", service: "b")])
        try #require(try await daemon.workspace("demo").existing("b").state == .running)
        try #require(await peer.requests == 6)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func sameDaemonDependencyRecoveryRetainsItsBudget() async throws {
        let trial = try Evidence.Trial(["boundary/executed/allocation/dependencyBudget"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            networks: fixture.connected.networks,
            dependsOn: ["db"]
        )
        try await send(.project(.up, ["app": spec, "db": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let dependency = try await daemon.workspace("demo").existing("db")
        let disk = try #require(try app.load()?.id)
        await guest.pauseBeforeStop {
            await db.exit(0)
            try await waitFor("dependency exit") { await dependency.state == .exited }
        }
        let pending = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(pending.code == 2)
        await peer.denyReservations(true)
        try await send(.project(.start, nil, ["db"]), to: daemon)
        _ = await daemon.review(.home)
        try await waitFor("first allocation") { await peer.allocations == 1 }
        for (offset, count) in [(89, 1), (1, 2), (179, 2), (1, 3), (300, 3), (300, 3)] {
            clock.advance(by: .seconds(offset))
            _ = await daemon.review(.container(fixture.owner, disk))
            _ = await daemon.review(.home)
            try #require(await peer.allocations == count)
        }
        try #require(try app.allocationRecoveryExhausted(disk))
        try #require(await daemon.hostRetries.entries[fixture.owner] == nil)
        try await daemon.shutdown()
        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await peer.allocations == 3)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
