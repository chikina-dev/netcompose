import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    private func damageReservations(missing: Bool) throws {
        let store = try NetworkReservationStore(home: home, project: "demo")
        try #require(try store.protectedSubnets().contains("10.72.0.0/24"))
        try store.db.update { try $0.write(store.key, missing ? nil : Data("broken".utf8)) }
    }

    private func reopen(_ first: Daemon, using runtime: FakeRuntime) async throws -> Daemon {
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        return next
    }

    @Test(arguments: [false, true])
    func fullDownReleasesUnattachedSubnet(missing: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/unattached/missing=\(missing)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        let spec = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [fixture.lan]
        )
        try await send(.up(spec, selected: [], build: false), to: first)
        try await first.shutdown()
        try damageReservations(missing: missing)
        let runtime = FakeRuntime()
        let next = try await reopen(first, using: runtime)
        try #require(await runtime.networks.reservedSubnets().contains("10.72.0.0/24"))
        let result = await next.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await !runtime.networks.reservedSubnets().contains("10.72.0.0/24"))
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func damagedReservationStillAllowsCleanup(survivingLease: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/damaged/lease=\(survivingLease)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        if survivingLease {
            // Preserve the old session's state exactly as it was at process loss.
            await first.beginShutdown()
            try #require(try await peer.perform(.inspect).leases[fixture.owner] != nil)
        } else {
            try await first.shutdown()
            await peer.interrupt(.offline)
        }
        try damageReservations(missing: false)
        let runtime = FakeRuntime(networkService: peer)
        let next = try await reopen(first, using: runtime)
        await peer.interrupt(nil)
        let result = await next.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code == 0, "\(result.stderr)")
        let final = try await peer.perform(.inspect)
        try #require(final.leases[fixture.owner] == nil)
        try #require(final.bindings[fixture.owner] == nil)
        try #require(final.declarations["demo"] == nil)
        try #require(await !peer.reserved.contains("10.72.0.0/24"))
        try #require(try app.pendingRelease() == nil)
        try #require(await runtime.launchRequests == 0)
        try await next.shutdown()
        if survivingLease { try? await first.shutdown() }
        try trial.finish(.passed)
    }

    @Test func policyRetryRequiresVerifiedReservationsEvenWithALease() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/lease requires reservations"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let id = try #require(try app.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let retained = try #require(try await runtime.networkService.perform(.inspect).leases[fixture.owner])
        let store = try NetworkReservationStore(home: home, project: "demo")
        let original = try store.load()
        try damageReservations(missing: false)
        clock.advance(by: .milliseconds(100))
        try await waitFor("delivery of the retry") {
            await !member.hasRestartDeadline || clock.pending > 0
        }
        try await Controller.withMutations([member]) { _ in }
        try #require(await runtime.launchRequests == 1)
        try #require(try app.restartHistory(id).attempts == 0)
        try #require(try await runtime.networkService.perform(.inspect).leases[fixture.owner] == retained)
        try store.save(original)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitFor("revalidated retry") { await member.state == .running }
        try #require(await runtime.launchRequests == 2)
        try #require(try app.restartHistory(id).attempts == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func lostReleaseReceiptSurvivesDamagedReservationsAndReopen() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/lost receipt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let project = await first.workspace("demo")
        _ = try await project.run(
            .up,
            specs: ["app": fixture.offline],
            selected: [],
            source: .compose(unattached: [fixture.lan])
        )
        let owner = try #require(try app.projectIdentity())
        try damageReservations(missing: false)
        let fault = try WriteInterruption(subnetReceiptIn: home)
        let failure = try await #require(throws: RecoveryPending.self) {
            try await project.run(.down, selected: [])
        }
        try #require(fault.observed(failure.description))
        let release = try #require(try app.pendingRelease())
        try #require(release.owner == owner && release.id == failure.transaction)
        try #require(await peer.reserved.isEmpty)
        try #require(try app.projectIdentity() == nil)
        try fault.remove()

        await first.beginShutdown()
        let runtime = FakeRuntime(networkService: peer)
        let next = try await reopen(first, using: runtime)
        try #require(try app.pendingRelease() == nil)
        try #require(await peer.reserved.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func handoffDoesNotReinstallAnAlreadyRetiredSubnet(replaced: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/recovery/commit before reopen/replaced=\(replaced)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        try await first.shutdown()

        let files = try app
        let record = try #require(try files.load())
        var change = try files.begin(
            NetworkChange(project: "demo", requests: [:], retireProject: true),
            deleting: ["app": record.id],
            declaration: nil
        )
        _ = try await NetworkCoordinator.prepare(&change, networks: runtime.networks, storage: files)
        try files.recordStops([record])
        let controller = try Controller(files: files, runtime: runtime)
        let stopped = try await controller.stoppedTarget(for: change.id)
        try files.decide(change.id, stopped: [stopped], activating: [], leases: [:], declaration: nil)
        try await runtime.networks.perform(.commit(change.id))
        try #require(await runtime.networks.reservedSubnets().isEmpty)
        try #require(try files.pendingOperation()?.committed == true)

        // Simulate process loss after remote commit, before the local completion receipt.
        let peer = replaced ? FakeRuntime().networks : runtime.networks
        let next = try await reopen(first, using: FakeRuntime(networkService: peer))
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.projectIdentity() == nil)
        try #require(await peer.reservedSubnets().isEmpty)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test
    func healthyMemberCanReconnectWithoutRepairingItsSibling() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/partition reconnect"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let worker = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": fixture.offline, "worker": worker], []), to: first)
        try await first.shutdown()
        try Data().write(to: app.directory.appendingPathComponent("config.json"))
        await peer.interrupt(.offline)
        let runtime = FakeRuntime(networkService: peer)
        let next = try await reopen(first, using: runtime)
        try #require(await runtime.launchRequests == 0)
        await peer.interrupt(nil)

        let result = await next.handle(fixture.request(.project(.start, nil, ["worker"])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await runtime.launchRequests == 1)
        try #require(await next.isolated["demo"] != nil)
        try #require(await runtime.guests[fixture.owner] == nil)
        let repeated = await next.handle(fixture.request(.project(.start, nil, ["worker"])))
        try #require(repeated.code == 0)
        try #require(await runtime.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func repairedSiblingDoesNotBlockPendingRetirement(moved: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/ownership/sibling/moved=\(moved)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        let specs = ["app": fixture.offline, "broken": fixture.offline, "worker": worker]
        try await send(.project(.up, specs, []), to: first)
        let folder = try app.directory
        let config = try ContainerFiles(home: home, project: "demo", service: "broken").directory
            .appendingPathComponent("config.json")
        let backup = try Data(contentsOf: config)

        let fault = try moved ? WriteInterruption(beforeMoveReceipt: home) : nil
        if !moved {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        }
        let pending = await first.handle(fixture.request(.project(.down, nil, ["app"])))
        if !moved {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        try fault?.remove()
        try #require(pending.code == 0)
        try #require(try app.pendingOperations().isEmpty)
        try #require(try app.inspect().kind == .absent)
        let journal = RetirementJournal(home: home)
        try #require(try journal.pending().first?.movePending == true)
        let due = try #require(try journal.pending().first?.attempts.retryAt)
        try #require(FileManager.default.fileExists(atPath: folder.path) != moved)
        try? await first.shutdown()
        try Data().write(to: config)

        let runtime = FakeRuntime()
        let clock = ManualClock(wallNow: due.addingTimeInterval(-0.5))
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 1)
        try #require(try journal.pending().first?.attempts.started == 0)
        try await clock.waitForAlarm(in: .milliseconds(500))
        clock.advance(by: .milliseconds(500))
        try await waitFor("original retirement") { try journal.pending().isEmpty }
        try backup.write(to: config)
        let result = await next.handle(fixture.request(.project(.down, nil, ["app"])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await next.isolated["demo"] == nil)
        try #require(await runtime.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test
    func coldDetachInvalidatesEarlierCommitObservation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/fresh observation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": fixture.connected, "worker": spec], []), to: first)
        let folder = try app.directory
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.loseDetach()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let pending = await first.handle(fixture.request(.project(.down, nil, ["app"])))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try #require(pending.code != 0)
        try #require(try app.pendingOperation()?.committed == true)
        try #require(try await peer.perform(.inspect).bindings[fixture.owner] != nil)
        await first.beginShutdown()

        let replacement = FakeRuntime(networkService: peer)
        clock.advance(by: .seconds(1))
        let next = Daemon(home: home, runtime: replacement, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.isolated["demo"] == nil)
        try #require(await replacement.launchRequests == 1)
        let current = try await peer.perform(.inspect)
        try #require(current.bindings[fixture.owner] == nil)
        try #require(current.leases[fixture.owner] == nil)
        try #require(try app.pendingOperations().isEmpty)
        try await next.shutdown()
        try? await first.shutdown()
        try trial.finish(.passed)
    }
}
