import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension ResourceMutation {
    /// Keep the oracle fixed. A changed input or a missing wakeup alone
    /// does not establish that the regression would have been detected.
    func verify<Observation>(
        _ observed: Observation,
        mutant: Observation,
        satisfies requirement: (Observation) throws -> Bool
    ) throws {
        let trial = try Evidence.Trial([rule])
        let accepted = try requirement(observed)
        let survived = try requirement(mutant)
        try #require(accepted, "Baseline failed for \(rawValue)")
        try #require(!survived, "Undetected mutation: \(rawValue)")
        try trial.finish(.passed)
    }
}


/// Pause the active restart, not the daemon's preliminary read-only survey.
private actor RestartInspection: NetworkService {
    private let network = FakeRuntime().networks
    private var armed = false
    private var gate: CheckedContinuation<Void, Never>?

    var paused: Bool { gate != nil }

    func arm() { armed = true }
    func resume() {
        gate?.resume()
        gate = nil
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        try await network.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .inspect = command, armed {
            armed = false
            await withCheckedContinuation { gate = $0 }
        }
        return try await network.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test func stopReceiptSurvivesDeathBeforeRestartReleasesItsSlot() async throws {
        let location = home
        defer { try? FileManager.default.removeItem(at: location) }
        try await #require(processExitsWith: .signal(SIGKILL)) { [location = location as URL] in
            let fixture = RecoveryContractTests()
            let runtime = FakeRuntime()
            let catalog = try await fixture.makeCatalog(in: location)
            let daemon = Daemon(home: location, runtime: runtime, catalog: catalog)
            try await daemon.restore(StartupCleanup.run(in: location))
            let up = fixture.request(.project(.up, ["app": fixture.offline], []))
            guard await daemon.handle(up).code == 0 else { throw Problem("Missing running guest") }
            await runtime.pauseNextLaunch()
            Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
            try await runtime.waitForLaunch()
            let receipts = AsyncStream<UUID>.makeStream()
            Task {
                _ = await daemon.handle(
                    fixture.request(.project(.stop, nil, ["app"])),
                    registrations: receipts.continuation
                )
                receipts.continuation.finish()
            }
            var iterator = receipts.stream.makeAsyncIterator()
            guard let id = await iterator.next() else { throw Problem("Missing interrupt registration") }
            try terminateWriter(at: id.uuidString, witness: location.appendingPathComponent("stop-id"))
        }

        let marker = try String(contentsOf: location.appendingPathComponent("stop-id"), encoding: .utf8)
        let id = try #require(UUID(uuidString: marker))
        let store = LocalStorage(home: location)
        let pending = try #require(try store.pendingRequest(id))
        let record = try #require(try app.load())
        try #require(pending.action == .stop && pending.targets == ["app": record.id])
        try #require(record.manuallyStopped)
        try #require(try app.interruptedStops() == [record.id])
        let runtime = FakeRuntime()
        let next = try await fixture.setup(runtime)
        try #require(await runtime.launchRequests == 0)
        try #require(try store.result(id)?.outcomes == ["app": .achieved])
        try #require(await next.observeResult(id).code == 0)
        try await next.shutdown()
    }

    @Test func resourceStopSurvivesRestartInspectionAndCrash() async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/01-inspection"])
        let location = home
        defer { try? FileManager.default.removeItem(at: location) }

        try await #require(processExitsWith: .signal(SIGKILL)) { [location = location as URL] in
            let fixture = RecoveryContractTests()
            let peer = RestartInspection()
            let runtime = FakeRuntime(networkService: peer)
            let catalog = try await fixture.makeCatalog(in: location)
            let daemon = Daemon(home: location, runtime: runtime, catalog: catalog)
            try await daemon.restore(StartupCleanup.run(in: location))
            let up = fixture.request(.project(.up, ["app": fixture.connected], []))
            guard await daemon.handle(up).code == 0, let guest = await runtime.current else {
                throw Problem("Missing running guest")
            }

            let files = try ContainerFiles(home: location, project: "demo", service: "app")
            await guest.observeStop {
                try terminateWriter(at: "guest stop", witness: location.appendingPathComponent("cut"))
            }
            await peer.arm()
            let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
            let waits = LifecycleRegressionTests()
            try await waits.waitFor("restart inspection") { await peer.paused }
            let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
            try await waits.waitFor("stop saved before inspection reply") {
                try !files.interruptedStops().isEmpty
            }
            await peer.resume()
            _ = await restart.value
            _ = await stop.value
            throw Problem("Did not reach the VM stop")
        }

        let witness = try String(contentsOf: location.appendingPathComponent("cut"), encoding: .utf8)
        try #require(witness == "guest stop")
        let saved = try #require(try app.load())
        try #require(try app.interruptedStops() == [saved.id])
        try #require(try app.restartIntent(saved.id) == nil)

        let runtime = FakeRuntime()
        let next = Daemon(
            home: location,
            runtime: runtime,
            catalog: try await fixture.makeCatalog(in: location)
        )
        try await next.restore(StartupCleanup.run(in: location))
        try #require(await runtime.launchRequests == 0)
        try #require(try await next.workspace("demo").existing("app").state == .stopped)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func resourceStopRetainsAllocationAfterWriteFailure(confirmation: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/resource/02-residualLease/confirmation=\(confirmation)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let id = try #require(try app.load()?.id)
        let guest = try #require(await runtime.current)
        let member = try await daemon.workspace("demo").existing("app")

        let input = try #require(
            RecoveryScenario.repeatedStops.first {
                $0.primary.effect == (confirmation ? .stopConfirmed : .stopIntent)
                    && $0.primary.timing == .before
            }
        )
        let fault = try #require(try DatabaseFault(in: home, fault: input.primary))
        let result = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try fault.remove()
        try #require(result.code != 0 && fault.observed(result.stderr))
        try #require(await guest.code == 0)
        let target = ReconciliationTarget.container(fixture.owner, id)
        if confirmation {
            await daemon.scheduler().replace(target, at: nil)
            try #require(try await runtime.networks.perform(.inspect).leases[fixture.owner] != nil)
            try #require(await !member.obligations.isEmpty)
            // A notification-only inventory loses the owner when its one
            // delivery disappears. Reconstruct the queue from the real scan.
            var delivery = Schedule<ReconciliationTarget>()
            delivery.request(target, at: clock.now)
            delivery.replace(target, at: nil)
            let lost = delivery.takeDue(at: clock.now)
            for key in await daemon.discoverWork(.memory) { delivery.request(key, at: clock.now) }
            try ResourceMutation.lostStopDelivery.verify(delivery.takeDue(at: clock.now), mutant: lost) {
                $0.contains { $0.key == target }
            }
        }
        _ = await daemon.review(target)
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try app.interruptedStops().isEmpty)
        if try await runtime.networks.perform(.inspect).leases[fixture.owner] != nil {
            try #require(await member.obligations.contains(.release))
            clock.advance(by: .seconds(1))
            _ = await daemon.review(target)
        }
        // The timer and the explicit review can race for the same owner.
        // Read the receipt after that owner leaves its mutation slot.
        let files = try app
        try await Controller.withMutations([member]) { _ in
            try #require(try await runtime.networks.perform(.inspect).leases[fixture.owner] == nil)
            try #require(try files.pendingNetworkRelease(id) == nil)
            try #require(try files.heldAllocation(id) == nil)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func manualStopPreservesColdDefinitionDeadline(stopAgain: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        try await send(.project(.stop, nil, ["app"]), to: first)
        try await first.shutdown()

        let file = try app
        let record = try #require(try file.load())
        try #require(record.manuallyStopped)
        let clock = ManualClock()
        let catalog = await first.catalog
        let interrupted = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        await peer.set(.define)
        try await interrupted.restore(StartupCleanup.run(in: home))
        try #require(await peer.lostDefinitions == 1)
        let deadline = clock.wallDeadline(after: .seconds(90))
        try #require(try file.allocationWait(record.id)?.until == deadline)
        clock.advance(by: .seconds(40))
        try await interrupted.shutdown()

        let nextClock = ManualClock(wallNow: clock.wallNow)
        let next = Daemon(home: home, runtime: runtime, catalog: catalog, clock: nextClock)
        try await next.restore(StartupCleanup.run(in: home))
        let entry = try #require(await next.hostRetries.entries[fixture.owner])
        try #require(entry.deadline == nextClock.now + .seconds(50))
        try await nextClock.waitForAlarm(in: .seconds(50))
        nextClock.advance(by: .seconds(49))
        _ = await next.review(.home)
        try #require(await runtime.launchRequests == 1)
        try #require(try file.db.read { try $0.get(file.index)?.allocationAttempts == nil })
        if stopAgain {
            try await send(.project(.stop, nil, ["app"]), to: next)
            // Both stops leave the same manual bit. The command revision
            // must reject a late notification from the previous wait.
            try #require(throws: Problem.self) {
                try file.postponeAllocation(entry.attempt, until: deadline)
            }
            try #require(try file.allocationWait(record.id) == nil)
        }
        nextClock.advance(by: .seconds(1))
        try await next.waitForHostIdle()
        try #require(await runtime.launchRequests == (stopAgain ? 1 : 2))
        try #require(try file.load()?.manuallyStopped == stopAgain)
        try await next.shutdown()
    }

    @Test func manuallyStoppedUnlessStoppedRejectsColdPolicyWait() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .unlessStopped,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        try await send(.project(.stop, nil, ["app"]), to: first)
        try await first.shutdown()

        let file = try app
        let record = try #require(try file.load())
        let membership = try #require(try file.membership())
        var authority = RestorationAuthority()
        let invalid = try authority.begin(
            record.id,
            afterDaemonRestart: true,
            revision: file.allocationRevision(record.id, matching: nil),
            reason: .policy,
            ports: Set(record.boot.spec.ports.map(\.endpoint)),
            dependencies: LaunchDependencies([], in: membership)
        )
        try #require(throws: Problem.self) {
            try file.postponeAllocation(invalid, until: Date().addingTimeInterval(90))
        }
        try #require(try file.allocationWait(record.id) == nil)
    }

    @Test(arguments: [false, true])
    func resourceColdDefinitionLoss(oldLease: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/03-coldRestore/oldLease=\(oldLease)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        try await first.shutdown()

        if oldLease {
            let entry = try #require(try await peer.perform(.inspect).registrations[fixture.owner])
            let held = try await peer.perform(.acquire(.init(registration: entry)))
            let binding = NetworkBinding(try #require(held.leases[fixture.owner]))
            _ = try await peer.perform(.attach(binding))
            _ = try await peer.perform(.activate(binding))
        }

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.set(.define)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await peer.lostDefinitions == 1)
        if oldLease {
            try await clock.waitForAlarm(in: .seconds(1))
            clock.advance(by: .seconds(1))
            try await waitFor("old lease retired") { try await peer.perform(.inspect).leases.isEmpty }
        }
        let file = try app
        let attempts = try file.db.read { try $0.get(file.index)?.allocationAttempts?.started }
        try #require(attempts ?? 0 == 0)
        clock.advance(by: .seconds(oldLease ? 88 : 89))
        if !oldLease {
            // Supplying a premature timer must not advance the same attempt.
            let owner = fixture.owner
            let retries = await next.hostRetries
            let entry = try #require(retries.entries[owner])
            let submission = [owner: entry.attempt]
            var premature = HostRetries()
            premature.schedule(
                submission,
                at: clock.now,
                restoring: [owner: AllocationWait(until: clock.wallNow, final: entry.final)],
                wallTime: clock.wallNow
            )
            try ResourceMutation.ignoredDefinitionDelay.verify(
                retries.select(submission, at: clock.now),
                mutant: premature.select(submission, at: clock.now)
            ) { $0[owner] == nil }
            try #require(retries.select(submission, at: entry.deadline)[owner] == entry.attempt)
            _ = await next.review(.home)
            try #require(await next.hostRetries.entries[owner]?.attempt == entry.attempt)
            let charged = try file.db.read { try $0.get(file.index)?.allocationAttempts?.started }
            try #require(charged ?? 0 == 0)
        }
        try #require(await runtime.launchRequests == 1)
        clock.advance(by: .seconds(1))
        try await next.waitForHostIdle()
        try #require(await runtime.launchRequests == 2)
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func periodicScanReplaysLostDependencyWakeups() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/replayMissedWakeups"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = CleanupPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let worker = Spec(
            image: fixture.image,
            command: ["run"],
            networks: fixture.connected.networks,
            dependsOn: ["db"]
        )
        try await send(.project(.up, ["app": worker, "db": fixture.offline], []), to: first)
        try await first.shutdown()

        let file = try app
        let id = try #require(try file.load()?.id)
        let change = try file.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: file.restartSnapshot(["app": id])
        )
        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.set(.busy)
        try await daemon.restore(StartupCleanup.run(in: home))
        let workspace = await daemon.workspace("demo")
        let member = try await workspace.existing("app")
        let scheduler = await daemon.scheduler()

        // The expired attempt cannot launch while db is stopped. Retire its
        // unused lease, then drop the wake-up for the waiting operation.
        await peer.set(.releaseOnce)
        try await clock.waitForAlarm(in: .seconds(90))
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await waitFor("unused lease retired") {
            try await peer.failures == 1 && file.pendingNetworkRelease(id) == nil
        }
        try await waitFor("app waiting for db") { await daemon.hostRetries.hasWaiters }
        await scheduler.replace(.home, at: nil)
        try #require(try file.restartIntent(id) == .requested(change.id))
        try #require(try await peer.perform(.inspect).leases[fixture.owner] == nil)

        // Starting db through the workspace omits the daemon's command
        // completion notification. With scans disabled, the work is stuck.
        _ = try await workspace.run(.start, selected: ["db"])
        await scheduler.replace(.home, at: nil)
        clock.advance(by: .seconds(300))
        try #require(try file.restartIntent(id) == .requested(change.id))
        try #require(await daemon.hostRetries.hasWaiters)
        let withoutScans = await runtime.launchOwners
        try #require(withoutScans.count == 3)

        // No manual review or new command. The real memory scan must find
        // the same operation and launch it just once.
        await daemon.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(30) - .nanoseconds(1))
        try #require(await runtime.launchRequests == 3)
        clock.advance(by: .nanoseconds(1))
        try await waitFor("dependent launched by scan") { await member.state == .running }
        try await daemon.waitForHostIdle()
        try #require(try file.load()?.id == id)
        try #require(try file.restartIntent(id) == nil)
        try #require(await runtime.launchRequests == 4)
        let workerOwner = fixture.owner
        try ResourceMutation.disabledScans.verify(await runtime.launchOwners, mutant: withoutScans) {
            $0.filter { $0 == workerOwner }.count == 2
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func resourceDependencyAcrossDeadlines(loseRelease: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/04-dependency/loseRelease=\(loseRelease)"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = CleanupPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let db = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        let worker = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "other"))],
            dependsOn: ["db"]
        )
        try await send(.project(.up, ["app": worker, "db": db], []), to: first)
        try await first.shutdown()

        let file = try app
        let id = try #require(try file.load()?.id)
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try file.begin(
            change,
            deleting: [:],
            declaration: nil,
            restarting: ["app": id],
            localTargets: ["app": id]
        )
        // Both initial 90s windows expire before the two independent
        // prerequisite deadlines. Neither can shorten a charged wait.
        let earlier = ManualClock(wallNow: Date().addingTimeInterval(-75))
        let blocked = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: earlier)
        await peer.set(.busy)
        try await blocked.restore(StartupCleanup.run(in: home))
        let dbFile = try ContainerFiles(home: home, project: "demo", service: "db")
        let owner = Owner(project: "demo", service: "db")
        let attempts = await blocked.hostRetries.entries
        try dbFile.postponeAllocation(
            #require(attempts[owner]?.attempt),
            until: Date().addingTimeInterval(30)
        )
        try file.postponeAllocation(
            #require(attempts[fixture.owner]?.attempt),
            until: Date().addingTimeInterval(80)
        )
        await blocked.beginShutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        let start = clock.now
        let initial = try #require(await next.hostRetries.entries[owner])
        try await clock.waitForAlarm(in: initial.deadline - start)
        clock.advance(by: initial.deadline - start)
        try await waitFor("db deferred a second time") {
            await next.hostRetries.entries[owner]?.final == true
        }
        let dbDeadline = try #require(await next.hostRetries.entries[owner]?.deadline)
        let workerDeadline = try #require(await next.hostRetries.entries[fixture.owner]?.deadline)
        try #require(workerDeadline < dbDeadline)

        await peer.set(loseRelease ? .releaseOnce : .none)
        try await clock.waitForAlarm(in: workerDeadline - clock.now)
        clock.advance(by: workerDeadline - clock.now)
        try await clock.waitForAlarm(in: loseRelease ? .seconds(1) : dbDeadline - clock.now)
        if loseRelease {
            clock.advance(by: .seconds(1))
            try await waitFor("retry unused lease") { try file.pendingNetworkRelease(id) == nil }
            try #require(await peer.failures == 1)
        }
        try #require(try file.restartIntent(id) == .requested(change.id))
        try #require(await runtime.launchRequests == 2)
        try await clock.waitForAlarm(in: dbDeadline - clock.now)
        clock.advance(by: dbDeadline - clock.now)
        try await next.waitForHostIdle()
        try #require(try await next.workspace("demo").existing("db").state == .running)
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(try file.restartIntent(id) == nil)
        try #require(await runtime.launchOwners.filter { $0 == fixture.owner }.count == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


private actor CleanupPeer: NetworkService {
    enum Fault { case none, busy, releaseOnce, release, cancellation }
    private let network = FakeRuntime().networks
    private var fault = Fault.none
    private(set) var failures = 0

    func set(_ value: Fault) {
        fault = value
        failures = 0
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch (command, fault) {
        case (.restore(let requests), .busy) where !requests.isEmpty,
            (.restore(let requests), .cancellation) where !requests.isEmpty:
            throw HostUnavailable("host allocation unavailable")
        case (.advance, .cancellation), (.release, .release), (.release, .releaseOnce):
            failures += 1
            if fault == .releaseOnce { fault = .none }
            throw Problem("cleanup unavailable")
        default:
            return try await network.perform(command)
        }
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func resourceExhaustedCleanupAcrossReopen(cancelling: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/resource/05-cleanupBudget/cancelling=\(cancelling)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = CleanupPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        let id = try #require(try app.load()?.id)
        let writer: Daemon
        if cancelling {
            try await first.shutdown()
            await peer.set(.cancellation)
            writer = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
            try await writer.restore(StartupCleanup.run(in: home))
        } else {
            writer = first
            await peer.set(.release)
            let result = await first.handle(fixture.request(.project(.stop, nil, [])))
            try #require(result.code == 2)
        }
        for seconds in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(seconds))
            clock.advance(by: .seconds(seconds))
        }
        try await waitFor("initial cleanup and three retries") { await peer.failures == 4 }
        let member = try await writer.workspace("demo").existing("app")
        try await Controller.withMutations([member]) { _ in () }
        try #require(try app.pendingNetworkRelease(id)?.attempts == 3)
        if !cancelling {
            let survey = try Evidence.Trial(["boundary/executed/cleanupBudget/commandSurvey"])
            for command in [Action.up, .down] {
                let request = fixture.request(
                    .project(command, command == .up ? ["app": spec] : nil, ["app"])
                )
                let interruption =
                    command == .down
                    ? try WriteInterruption(projectOperationIn: home, removing: false) : nil
                let response = await writer.handle(request)
                try interruption?.remove()
                if let interruption { try #require(interruption.observed(response.stderr)) }
                try #require(response.code != 0)
                try #require(await peer.failures == 4)
                try #require(try app.pendingNetworkRelease(id)?.attempts == 3)
            }
            try survey.finish(.passed)
        }
        if cancelling {
            try await clock.waitForAlarm(in: .seconds(76))
            clock.advance(by: .seconds(76))
            try await writer.waitForHostIdle()
            try #require(await peer.failures == 4)
        }
        await writer.beginShutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await writer.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await peer.failures == 4)
        try #require(try app.pendingNetworkRelease(id)?.attempts == 3)
        if !cancelling {
            let exhausted = try #require(try app.pendingNetworkRelease(id))
            let encoded = try JSONEncoder().encode(exhausted)
            var record = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            record["attempts"] = 0
            let reset = try JSONDecoder().decode(
                NetworkRelease.self,
                from: JSONSerialization.data(withJSONObject: record)
            )
            try ResourceMutation.resetCleanupBudget.verify(exhausted, mutant: reset) { release in
                var copy = release
                do {
                    try copy.reserve(at: clock.wallNow)
                    return false
                } catch is Problem { return true }
            }
            try #require(await peer.failures == 4)
        }
        await peer.set(.none)
        try await send(.project(.stop, nil, []), to: next)
        try #require(try app.pendingNetworkRelease(id) == nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func exhaustedReturnTransfersOnlyAtRemovalCommit(full: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/cleanupBudget/down/\(full)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = CleanupPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let specs = ["app": fixture.connected, "peer": fixture.connected]
        try await send(.project(.up, specs, []), to: daemon)
        let before = try await peer.perform(.inspect)
        let sibling = Owner(project: "demo", service: "peer")
        let other = try #require(before.bindings[sibling])
        let disk = try #require(try app.load()?.id)
        await peer.set(.release)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2)
        for delay in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(delay))
            clock.advance(by: .seconds(delay))
        }
        try await waitFor("return exhausted") { await peer.failures == 4 }
        try #require(try app.pendingNetworkRelease(disk)?.attempts == 3)

        let output = try await send(.project(.down, nil, full ? [] : ["app"]), to: daemon)
        let id = try #require(output.operationID)
        let reopened = LocalStorage(home: home)
        try #require(try reopened.result(id)?.code == 0)
        try #require(try app.load() == nil)
        try #require(await peer.failures == 4)
        let after = try await peer.perform(.inspect)
        try #require(after.leases[fixture.owner] == nil && after.transactions.isEmpty)
        try #require(full ? after.leases.isEmpty : after.isActive(other))
        await peer.set(.none)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceSubnetAfterProjectRetirement() async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/06-retiredNetwork"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let clock = ManualClock()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(
            .up,
            specs: ["app": fixture.offline],
            selected: [],
            source: .compose(unattached: [fixture.lan])
        )
        let fault = try WriteInterruption(subnetReceiptIn: home)
        let down = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try fault.remove()
        try #require(down.code == 2 && fault.observed(down.stderr))
        let release = try #require(try app.pendingRelease())
        try #require(try app.projectIdentity() == nil)
        try #require(await peer.reserved.isEmpty)

        let file = try app
        let target = ReconciliationTarget.retiredNetwork("demo", release)
        try file.db.update { try $0.write(file.retirement, nil) }
        let missing = await daemon.discoverWork(.durable)
        try file.db.update { try $0.put(file.retirement, release) }
        let foreign = SubnetRelease(id: release.id, owner: ProjectID())
        _ = await daemon.review(.retiredNetwork("demo", foreign))
        try #require(try file.pendingRelease() == release)
        let targets = await daemon.discoverWork(.durable)
        try ResourceMutation.lostRetirement.verify(targets, mutant: missing) { $0.contains(target) }
        if let deadline = await daemon.review(target) {
            clock.advance(by: max(.zero, deadline - clock.now))
            _ = await daemon.review(target)
        }
        try #require(try app.pendingRelease() == nil)

        _ = try await workspace.run(
            .up,
            specs: ["app": fixture.offline],
            selected: [],
            source: .compose(unattached: [fixture.lan])
        )
        let current = try #require(try app.projectIdentity())
        try #require(current != release.owner)
        let before = try await peer.perform(.inspect)
        _ = await daemon.review(target)
        let after = try await peer.perform(.inspect)
        try #require(after.declarations["demo"]?.id == current)
        try #require(before.protectedSubnets == after.protectedSubnets)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceDiskMissingIntentBeforePublication() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/07-registeredDisk"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try app
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(fixture.offline)
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        while try files.db.read({ try $0.get(files.index) }) == nil {
            try #require(try await creation.advance(using: runtime))
        }
        let registered = try #require(try files.db.read { try $0.get(files.index) })
        let folder = files.root.appendingPathComponent(".creating-\(registered.id)")
        let published = files.root.appendingPathComponent(registered.id.description)
        try #require(try StorageIdentity(in: folder) == registered.storage)
        try files.db.update { try $0.write(files.index, nil) }

        let before = try ContainerFiles.unindexedStorage(in: home)
        let daemon = try await fixture.setup(runtime)
        try #require((try? StorageIdentity(in: folder)) == registered.storage)
        try #require(!FileManager.default.fileExists(atPath: published.path))
        let disks = try files.db.read { try $0.select("SELECT container_id FROM disks") }
        try #require(disks == [[registered.id.description]])
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()

        // The physical directory is unchanged. Remove only the last owner
        // witness and verify the same scan now reports an unbound path.
        try files.db.update { rows in
            let deleted = try rows.change(
                "DELETE FROM disks WHERE container_id=?",
                [registered.id.description]
            )
            try #require(deleted == 1)
        }
        let after = try ContainerFiles.unindexedStorage(in: home)
        try ResourceMutation.missingDiskOwner.verify(before, mutant: after) { $0["demo"] != nil }
        try #require(after["@disk/\(registered.id)"] != nil)
        try #require(try StorageIdentity(in: folder) == registered.storage)
        try trial.finish(.passed)
    }

    @Test func resourceMalformedLeaseDoesNotHideHealthyProject() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/08-corruptLease"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let lease = try #require(try await peer.perform(.inspect).leases[fixture.owner])
        await peer.interrupt(.commit)
        let other = try ContainerFiles(home: home, project: "other", service: "peer")
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "other"))]
        )
        let up = Request(project: other.project, service: "", command: .project(.up, ["peer": spec], []))
        let result = await daemon.handle(up)
        try #require(result.code == 2)
        await peer.interrupt(nil)
        let change = try #require(try other.pendingOperation()?.change.id)
        await daemon.dropConfirmation(change)
        let files = try app
        let healthy = try #require(try other.projectIdentity())
        let target = ReconciliationTarget.project(other.project, healthy)
        // With a shared throwing decoder the healthy row is reached only
        // while the preceding lease decodes. Verify both before corruption.
        func joinedRead() throws -> Set<ReconciliationTarget> {
            try files.db.read { rows in
                _ = try rows.get(files.index)
                guard let project = try rows.get(other.projectKey) else { return [] }
                return [.project(other.project, project.id)]
            }
        }
        try #require(try joinedRead().contains(target))
        try files.db.update { rows in
            let raw = try #require(try rows.data(files.index))
            var page = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let bytes = try JSONEncoder().encode(NetworkRelease(lease, binding: nil))
            var release = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            release["attempts"] = 4
            page["networkRelease"] = release
            try rows.write(files.index, JSONSerialization.data(withJSONObject: page))
        }

        let shared = (try? joinedRead()) ?? []
        let report = await daemon.handle(fixture.request(.health))
        try #require(report.stdout.contains("demo") && report.stdout.contains("app"))
        let discovered = await daemon.discoverWork(.durable)
        try ResourceMutation.sharedDecodeFailure.verify(discovered, mutant: shared) { $0.contains(target) }
        _ = await daemon.review(target)
        clock.advance(by: .seconds(1))
        _ = await daemon.review(target)
        try #require(try other.pendingOperations().isEmpty)
        try #require(await runtime.gates.last?.isPublished == true)
        try? await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func resourceUnrelatedCommitCannotBypassDeadline(cancel: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/09-backoff/cancel=\(cancel)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.guests[fixture.owner])
        await network.interrupt(.commit)
        let other = fixture.request(.project(.up, ["app": spec, "peer": fixture.connected], ["peer"]))
        let second = await daemon.handle(other)
        await network.interrupt(nil)
        try #require(second.code == 2)
        let transaction = try #require(try app.pendingOperation()?.change.id)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .milliseconds(850))
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let store = try NetworkReservationStore(home: home, project: "demo")
        let original = try store.load()
        try store.db.update { try $0.write(store.key, Data("broken".utf8)) }
        clock.advance(by: .milliseconds(100))
        try await waitFor("preparation deferred") {
            await member.nextDeadline == clock.now + .milliseconds(100)
        }
        try store.save(original)
        try #require(await runtime.launchRequests == 2)
        clock.advance(by: .milliseconds(50))
        try await daemon.waitForConfirmations([transaction])
        try #require(await runtime.launchRequests == 2)
        if !cancel {
            let id = try #require(try app.load()?.id)
            let deadline = try #require(await member.nextDeadline)
            let exit = try #require(try app.restartHistory(id).unconsumed)
            let ticket = RestartTicket(
                container: id,
                exit: exit.generation,
                deadline: clock.now - .milliseconds(50)
            )
            let preparation = RetrySchedule.deferred(ticket, retryAt: deadline)
            let erased = RetrySchedule.deferred(ticket)
            try ResourceMutation.erasedBackoff.verify(preparation, mutant: erased) {
                $0.awaitingCommit == nil
            }
            try #require(erased.awaitingCommit == ticket)
            _ = await daemon.review(.container(fixture.owner, id))
            try #require(await member.nextDeadline == deadline)
            try #require(await runtime.launchRequests == 2)
        }
        if cancel { try await send(.project(.stop, nil, ["app"]), to: daemon) }
        clock.advance(by: .milliseconds(50) - .nanoseconds(1))
        try #require(await runtime.launchRequests == 2)
        clock.advance(by: .nanoseconds(1))
        if !cancel { try await waitFor("due retry") { await member.state == .running } }
        let target = ReconciliationTarget.container(fixture.owner, try #require(try app.load()?.id))
        _ = await daemon.review(target)
        clock.advance(by: .nanoseconds(1))
        _ = await daemon.review(target)
        try #require(await runtime.launchRequests == (cancel ? 2 : 3))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
