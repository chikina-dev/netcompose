import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.serialized, .timeLimit(.minutes(1)))
struct NetworkCleanupTests {
    @Test func cleanupDeadlineAndBudgetTravelTogether() throws {
        let registration = NetworkRegistration(
            owner: Owner(project: "demo", service: "app"),
            identity: .container(ProjectID(), ContainerID()),
            requests: [],
            instance: InstanceID()
        )
        var lease = Lease(instance: registration.instance, owner: registration.owner, links: [], requests: [])
        lease.registration = registration
        let pending = [
            NetworkRelease(acquiring: registration),
            NetworkRelease(lease, binding: nil),
            NetworkRelease(lease, binding: nil, transfer: LeaseTransfer(registration)),
        ]
        for var release in pending {
            var now = Date(timeIntervalSinceReferenceDate: 1000)
            release.markInitialAttempt(at: now)
            for (index, delay) in [1, 3, 10].enumerated() {
                let saved = try JSONEncoder().encode(release)
                var reopened = try JSONDecoder().decode(NetworkRelease.self, from: saved)
                now.addTimeInterval(Double(delay) - 0.5)
                #expect(reopened.remainingDelay(at: now) == .milliseconds(500))
                #expect(throws: NetworkRetryDeferred.self) { try reopened.reserve(at: now) }
                #expect(reopened == release)
                now.addTimeInterval(0.5)
                try reopened.reserve(at: now)
                #expect(reopened.attempts == index + 1)
                release = reopened
            }
            #expect(release.retryAt == nil)
            #expect(throws: Problem.self) { try release.reserve(at: now) }
        }
    }

    @Test(arguments: CleanupBoundary.allCases)
    func cleanupContract(_ scenario: CleanupBoundary) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        switch scenario {
        case .roundTrip, .legacy, .ambiguous, .empty, .missingLease, .negative, .excessive, .newGeneration:
            try verifyStorage(scenario)
        case .offline, .applied, .exhausted, .lostNotice:
            try await LifecycleRegressionTests().retryCleanup(scenario)
        case .waitingDependency:
            try await LifecycleRegressionTests().retryDependency()
        case .firstWait, .lastWait, .lostFinalDefinition, .requestWrite:
            try await LifecycleRegressionTests().retryAllocation(scenario)
        }
        try trial.finish(.passed)
    }

    private func verifyStorage(_ scenario: CleanupBoundary) throws {
        let owner = Owner(project: "demo", service: "app")
        let registration = NetworkRegistration(
            owner: owner,
            identity: .container(ProjectID(), ContainerID()),
            requests: [],
            instance: InstanceID()
        )
        var lease = Lease(instance: registration.instance, owner: owner, links: [], requests: [])
        lease.registration = registration
        let binding = NetworkBinding(lease)
        let change = LeaseTransfer(registration)
        let cancel = NetworkRelease(acquiring: registration)
        let release = NetworkRelease(lease, binding: binding)
        let transfer = NetworkRelease(lease, binding: binding, transfer: change)

        func row(_ record: NetworkRelease) throws -> [String: Any] {
            let data = try JSONEncoder().encode(record)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func decode(_ object: [String: Any]) throws -> NetworkRelease {
            try JSONDecoder().decode(
                NetworkRelease.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }

        var damaged = try row(release)
        switch scenario {
        case .roundTrip:
            let records = [release, cancel, transfer]
            try #require(Set(records.map(\.operation.kind)) == Set(NetworkRelease.Operation.Kind.allCases))
            for record in records {
                try #require(try decode(row(record)) == record)
            }
            return
        case .legacy:
            damaged["generation"] = nil
            let old = try decode(damaged)
            try #require(old.allocation == lease.id && old.attachment == binding.id)
            try #require(old.accepts(lease))
            return
        case .newGeneration:
            lease.registration?.generation = Generation()
            try #require(!release.accepts(lease) && !transfer.accepts(lease))
            lease.registration?.transfer = change.operation
            try #require(!release.accepts(lease) && transfer.accepts(lease))
            return
        case .ambiguous: damaged["acquisition"] = try row(cancel)["acquisition"]
        case .empty: damaged = try row(cancel).filter { $0.key != "acquisition" }
        case .missingLease: damaged = try row(transfer).filter { $0.key != "allocation" }
        case .negative: damaged["attempts"] = -1
        case .excessive: damaged["attempts"] = 4
        default: throw Problem("Unexpected cleanup record")
        }
        try #require(throws: Problem.self) { try decode(damaged) }
    }
}


private actor ReleasePeer: NetworkService {
    let manager = FakeRuntime().networks
    private(set) var releases = 0
    private var failure: CleanupBoundary?

    func set(_ fault: CleanupBoundary?) { failure = fault }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .inspect = command, failure == .offline { throw Problem("Observation unavailable") }
        if case .release = command {
            releases += 1
            if failure == .applied { _ = try await manager.perform(command) }
            if failure != nil { throw Problem("Release not confirmed") }
        }
        return try await manager.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test func unavailableReturnJournalKeepsTheStoppedOwnerAndBlocksDispatch() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = ReleasePeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let files = try app
        let id = try #require(try files.load()?.id)
        let held = try #require(try files.heldAllocation(id))
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER deny_return BEFORE INSERT ON records
                WHEN NEW.namespace='containers/demo'
                AND json_type(CAST(NEW.value AS TEXT), '$.networkRelease') IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'cleanup reservation unavailable'); END
                """
            )
        }
        let result = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(result.code != 0)
        #expect(await peer.releases == 0)
        #expect(try files.load()?.manuallyStopped == true)
        #expect(try files.heldAllocation(id) == held)
        #expect(try files.pendingNetworkRelease(id) == nil)
        #expect(try await peer.perform(.inspect).leases[fixture.owner] == held)

        try files.db.update { try $0.execute("DROP TRIGGER deny_return") }
        _ = await daemon.review(.container(fixture.owner, id))
        try await clock.waitForAlarm(in: .seconds(1))
        let pending = try #require(try files.pendingNetworkRelease(id))
        #expect(pending.accepts(held) && pending.attempts == 0)
        clock.advance(by: .seconds(1))
        try await waitFor("deferred return settled") { try files.heldAllocation(id) == nil }
        #expect(await peer.releases == 1)
        try await daemon.shutdown()
    }

    @Test func reopenedControllerHonorsPartiallyElapsedReleaseDeadline() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let net = ReleasePeer()
        let runtime = FakeRuntime(networkService: net)
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        let id = try #require(try app.load()?.id)
        await net.set(.exhausted)
        try #require(await first.handle(fixture.request(.project(.stop, nil, []))).code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await clock.waitForAlarm(in: .seconds(3))
        let saved = try #require(try app.pendingNetworkRelease(id))
        try #require(saved.attempts == 1)
        await first.beginShutdown()

        let fresh = ManualClock(wallNow: clock.wallNow.addingTimeInterval(2))
        let reopened = try Controller(files: app, runtime: runtime, clock: fresh)
        await net.set(nil)
        await #expect(throws: NetworkRetryDeferred.self) {
            try await reopened.reconcileNetworkWork(beforeLaunch: true)
        }
        #expect(try app.pendingNetworkRelease(id) == saved)
        #expect(await net.releases == 2)
        #expect(await reopened.nextDeadline == fresh.now + .seconds(1))
        fresh.advance(by: .seconds(1))
        _ = await reopened.reviewDeadlines(for: id)
        #expect(try app.pendingNetworkRelease(id) == nil)
        #expect(await net.releases == 3)
        try await reopened.shutdown()
    }

    fileprivate func retryCleanup(_ scenario: CleanupBoundary) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let net = ReleasePeer()
        let runtime = FakeRuntime(networkService: net)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let id = try #require(try app.load()?.id)
        let member = try await daemon.workspace("demo").existing("app")
        await net.set(scenario == .offline ? .exhausted : scenario)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(stop.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        let original = try #require(try app.pendingNetworkRelease(id))
        try #require(original.attempts == 0)
        try #require(await net.releases == 1)

        switch scenario {
        case .offline:
            await net.set(.offline)
            clock.advance(by: .seconds(1))
            try await clock.waitForAlarm(in: .seconds(1))
            try #require(try app.pendingNetworkRelease(id) == original)
            try #require(await net.releases == 1)
            await net.set(nil)
            clock.advance(by: .seconds(1))

        case .applied:
            clock.advance(by: .seconds(1))

        case .exhausted:
            for delay in [1, 3, 10] {
                try await clock.waitForAlarm(in: .seconds(delay))
                clock.advance(by: .seconds(delay))
            }
            try await waitFor("last automatic release") { await net.releases == 4 }
            try await Controller.withMutations([member]) { _ in () }
            try #require(try app.pendingNetworkRelease(id)?.attempts == 3)
            try #require(await member.nextDeadline == nil)
            _ = await daemon.review(.container(fixture.owner, id))
            try #require(await net.releases == 4)
            let report = await daemon.handle(fixture.request(.health))
            try #require(report.stdout.contains("cleanup retries exhausted"))
            await net.set(nil)
            try await send(.project(.stop, nil, []), to: daemon)

        case .lostNotice:
            let scheduler = try #require(await daemon.reviews)
            await scheduler.replace(.container(fixture.owner, id), at: nil)
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            await net.set(nil)
            clock.advance(by: .seconds(30))

        default: throw Problem("Unexpected cleanup outcome")
        }

        try await waitFor("confirmed release") { try app.pendingNetworkRelease(id) == nil }
        try #require(try await net.perform(.inspect).leases[fixture.owner] == nil)
        try #require(await net.releases == (scenario == .applied ? 1 : scenario == .exhausted ? 5 : 2))
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try #require(clock.pending == 0)
    }
}


extension LifecycleRegressionTests {
    fileprivate func retryAllocation(_ scenario: CleanupBoundary) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let net = AdmissionPeer()
        let runtime = FakeRuntime(networkService: net)
        let first = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        try await first.shutdown()

        let file = try app
        let id = try #require(try file.load()?.id)
        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        if scenario == .requestWrite {
            let fault = try WriteInterruption(in: home, allocation: .request)
            try await daemon.restore(StartupCleanup.run(in: home))
            try fault.remove()
            try #require(try file.pendingNetworkRelease(id) == nil)
            try #require(try file.db.read { try $0.get(file.index)?.allocationAttempts } == nil)
            try #require(await runtime.launchRequests == 1)
            try await send(.project(.start, nil, ["app"]), to: daemon)
            try await daemon.shutdown()
            return
        }

        await net.set(.busy)
        try await daemon.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        let final = scenario != .firstWait
        if final {
            clock.advance(by: .seconds(90))
            try await clock.waitForAlarm(in: .seconds(180))
        }
        let original = try #require(await daemon.hostRetries.entries[fixture.owner])
        try #require(original.final == final)

        if scenario == .lostFinalDefinition {
            await net.set(.define)
            clock.advance(by: .seconds(180))
            try await clock.waitForAlarm(in: .seconds(90))
            let retried = try #require(await daemon.hostRetries.entries[fixture.owner])
            try #require(retried.attempt == original.attempt && retried.final)
            try #require(await net.lostDefinitions == 1)
            try #require(try file.db.read { try $0.get(file.index)?.allocationAttempts?.started } == 2)
            try #require(await runtime.launchRequests == 1)
            clock.advance(by: .seconds(90))
            try await daemon.waitForHostIdle()
            try #require(await runtime.launchRequests == 2)
            try #require(try file.allocationWait(id) == nil)
            try await daemon.shutdown()
            return
        }

        // Recreate the daemon with a new monotonic clock. The saved date
        // changes when to retry without authorizing the old process's attempt.
        try await daemon.shutdown()
        let wait = try #require(try file.allocationWait(id))
        try #require(wait.final == final)
        await net.set(.none)
        let fresh = ManualClock(wallNow: clock.wallNow)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: fresh)
        try await next.restore(StartupCleanup.run(in: home))
        let resumed = try #require(await next.hostRetries.entries[fixture.owner])
        try #require(resumed.attempt.target == id && resumed.attempt != original.attempt)
        try #require(resumed.final == final)
        try #require(try file.allocationWait(id) == wait)
        let delay = fresh.now.duration(to: resumed.deadline)
        try #require(delay > .zero && delay <= .seconds(final ? 180 : 90))
        try await fresh.waitForAlarm(in: delay)
        fresh.advance(by: delay - .nanoseconds(1))
        try #require(await runtime.launchRequests == 1)
        fresh.advance(by: .nanoseconds(1))
        try await next.waitForHostIdle()
        try #require(await runtime.launchRequests == 2)
        try #require(try file.allocationWait(id) == nil)
        try await next.shutdown()
    }
}


extension LifecycleRegressionTests {
    fileprivate func retryDependency() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = AdmissionPeer()
        let runtime = FakeRuntime(networkService: network)
        let old = try await fixture.setup(runtime)
        let db = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        try await send(.project(.up, ["app": worker, "db": db], []), to: old)
        try await old.shutdown()

        let files = try app
        let target = ["app": try #require(try files.load()?.id)]
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(change, deleting: [:], declaration: nil, restarting: target, localTargets: target)

        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await network.set(.busy)
        try await daemon.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        let before = await daemon.hostRetries.entries.mapValues(\.attempt)
        try #require(before.count == 2)

        await network.set(.define)
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(90))
        try #require(await daemon.hostRetries.entries.mapValues(\.attempt) == before)
        try #require(await runtime.launchRequests == 2)
        let member = try await daemon.workspace("demo").existing("app")
        try #require(try await member.pendingRestart() == .requested(change.id))

        clock.advance(by: .seconds(90))
        try await daemon.waitForHostIdle()
        try #require(await member.state == .running)
        try #require(try await member.pendingRestart() == nil)
        try #require(await runtime.launchRequests == 4)
        try #require(await daemon.hostRetries.entries.isEmpty)
        try await daemon.shutdown()
    }
}
