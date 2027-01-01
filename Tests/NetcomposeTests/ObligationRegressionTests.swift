import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import Synchronization
import TestModel
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test(arguments: ObligationScenario.allCases)
    func obligationContract(_ scenario: ObligationScenario) async throws {
        try await RecordedScenario.obligation(scenario).verify()
    }

    func runObligation(_ scenario: ObligationScenario, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        switch scenario {
        case .partialStop: try await stopWithMissingController(&trace)
        case .foreignStop: try await stopWithForeignTarget(&trace)
        case .damagedRetirement, .missingRetirement:
            try await RetirementJournalTests().inspectDamagedReceipt(scenario, trace: &trace)
        case .expiredStop: try await expireAcceptedStop(&trace)
        case .closingStream: try await closeBeforeDisconnect(&trace)
        case .missingMetadata, .retiredSibling, .isolatedRetry:
            try await isolatedMember(scenario, trace: &trace)
        case .interruptedExit: try await resumeSavedExit(&trace)
        case .releaseWrite: try await interruptReleaseRetry(&trace)
        case .lostDefinition: try await interruptHostRetry(&trace)
        }
    }

    private func stopWithMissingController(_ trace: inout RecordedTrace) async throws {
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let member = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .unlessStopped,
            networks: fixture.connected.networks
        )
        let local = Spec(image: fixture.image, command: ["run"], restart: .unlessStopped)
        try await send(.project(.up, ["app": member, "local": local], []), to: first)
        await first.beginShutdown()

        let configuration = try app.directory.appendingPathComponent("config.json")
        let original = try Data(contentsOf: configuration)
        try Data().write(to: configuration)
        let runtime = FakeRuntime(networkService: peer)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        let guest = try #require(await runtime.guests[Owner(project: "demo", service: "local")])
        try #require(await next.isolation["demo"]?.permitted == ["local"])
        trace.reachedBoundary()

        let result = await next.handle(fixture.request(.project(.stop, nil, [])))
        trace.check("exit code", expected: 2, actual: Int(result.code))
        trace.check("healthy stopped", expected: true, actual: await guest.code == 0)
        trace.check(
            "named unresolved",
            expected: true,
            actual: (result.stderr + result.stdout).contains("app")
        )

        try original.write(to: configuration)
        trace.check("stop saved", expected: true, actual: try app.load()?.manuallyStopped == true)
        try await next.shutdown()

        let fresh = FakeRuntime(networkService: peer)
        let cold = Daemon(home: home, runtime: fresh, catalog: await first.catalog, clock: ManualClock())
        try await cold.restore(StartupCleanup.run(in: home))
        trace.check("cold launches", expected: 0, actual: await fresh.launchRequests)
        try await cold.shutdown()
    }

    private func stopWithForeignTarget(_ trace: inout RecordedTrace) async throws {
        let first = try await fixture.setup(FakeRuntime())
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: first)
        _ = try await first.workspace("second").run(.up, specs: ["worker": spec], selected: [])
        try await first.shutdown()

        let files = try app
        let worker = try ContainerFiles(home: home, project: "second", service: "worker")
        let target = try #require(try files.load())
        let other = try #require(try worker.load())
        try files.recordStops([target])
        try files.db.update { rows in
            let saved = try #require(try rows.get(files.stops))
            let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
            let altered = json.replacingOccurrences(
                of: target.id.rawValue.uuidString,
                with: other.id.rawValue.uuidString
            )
            try #require(json != altered)
            try rows.write(files.stops, Data(altered.utf8))
        }
        trace.reachedBoundary()

        let fresh = FakeRuntime()
        let cold = Daemon(home: home, runtime: fresh, catalog: await first.catalog, clock: ManualClock())
        try await cold.restore(StartupCleanup.run(in: home))
        let launches = await fresh.launchOwners
        let sibling = Owner(project: "second", service: "worker")
        trace.check("wrong launches", expected: 0, actual: launches.count { $0 == fixture.owner })
        trace.check("independent launches", expected: 1, actual: launches.count { $0 == sibling })
        let running = try await cold.workspace("second").existing("worker").state == .running
        trace.check("independent running", expected: true, actual: running)
        try await cold.shutdown()
    }
}


extension RetirementJournalTests {
    fileprivate func inspectDamagedReceipt(
        _ scenario: ObligationScenario,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")

        let helper = RecoveryContractTests()
        let catalog = try await helper.makeCatalog(in: home)
        let original = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: ManualClock())
        try await original.restore(StartupCleanup.run(in: home))
        let spec = Spec(image: helper.image, command: ["run"], restart: .always)
        _ = try await original.workspace("other").run(.up, specs: ["worker": spec], selected: [])
        try await original.shutdown()

        let retired = try await retire(files, using: FakeRuntime())
        let folder = files.root.appendingPathComponent(".deleting-\(retired.id)")
        let initial = try StorageIdentity(in: folder)
        try files.db.update { rows in
            try rows.write(retired.key, scenario == .damagedRetirement ? Data("{}".utf8) : nil)
        }
        trace.reachedBoundary()

        let cold = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: ManualClock())
        do {
            try await cold.restore(StartupCleanup.run(in: home))
        } catch {
            trace.check("startup succeeded", expected: true, actual: false)
            trace.check("disk preserved", expected: true, actual: try StorageIdentity(in: folder) == initial)
            return
        }

        let status = try await cold.health()
        if scenario == .damagedRetirement {
            trace.check("startup succeeded", expected: true, actual: true)
            let running = try await cold.workspace("other").existing("worker").state == .running
            trace.check("independent running", expected: true, actual: running)
        } else {
            trace.check("reported", expected: true, actual: status.stdout.contains(retired.id.description))
        }
        trace.check("work visible", expected: true, actual: try ServiceHome(home).hasPendingWork())
        trace.check("disk preserved", expected: true, actual: try StorageIdentity(in: folder) == initial)
        try await cold.shutdown()
    }
}


extension RecordedTrace {
    fileprivate mutating func reachedBoundary() {
        check("reached", expected: true, actual: true)
        mark("result")
    }
}


extension LifecycleRegressionTests {
    private func expireAcceptedStop(_ trace: inout RecordedTrace) async throws {
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])

        await runtime.pauseNextLaunch()
        let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["b"]))) }
        try await runtime.waitForLaunch()
        let files = try [app, ContainerFiles(home: home, project: "demo", service: "b")]
        func heads() throws -> [CommandHead] {
            try files[0].db.read { rows in
                try files.map { file in
                    guard let head = try rows.get(file.index)?.head else {
                        throw Problem("Missing command head")
                    }
                    return head
                }
            }
        }
        let prior = try heads()
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app", "b"]))) }
        let store = LocalStorage(home: home)
        let id: UUID
        let accepted: [CommandHead]
        let response: Output
        do {
            try await waitFor("accepted stop") { try app.load()?.manuallyStopped == true }
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(31))
            response = await stop.value
            id = try #require(response.operationID)
            let pending = try #require(try store.pendingRequest(id))
            try #require(Set(pending.targets.keys) == ["app", "b"])
            accepted = try heads()
            try #require(accepted[0].operation == accepted[1].operation)
            try #require(accepted.map(\.revision) == prior.map { $0.revision + 1 })
            _ = await daemon.review(.operation(id))
            try #require(await daemon.observeResult(id).code == 2)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        trace.reachedBoundary()
        await runtime.resumeLaunch()
        _ = await restart.value

        trace.check("caller pending", expected: true, actual: response.code == 2)
        let stopped = await eventually { await guest.code == 0 }
        trace.check("target stopped", expected: true, actual: stopped)
        trace.check("stop saved", expected: true, actual: try app.load()?.manuallyStopped == true)
        try await waitFor("original stop result") { try store.result(id)?.code == 0 }
        try #require(try store.result(id)?.outcomes == ["app": .achieved, "b": .achieved])
        try #require(try heads() == accepted)
        try await daemon.shutdown()
    }

    private func closeBeforeDisconnect(_ trace: inout RecordedTrace) async throws {
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        let writer = BlockedOutput()
        let io = SessionIO(write: writer.write)
        defer { writer.release() }
        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        let guest = try #require(await runtime.current)
        let member = try await daemon.workspace("demo").existing("app")
        try Data("output".utf8).write(to: app.directory.appendingPathComponent("stdout.log"))
        try await waitFor("foreground writer") { writer.started }

        let storage = LocalStorage(home: home)
        let id = try #require(try storage.unfinishedRequests().first)
        let shutdown = Task { try await daemon.shutdown() }
        try await waitFor("VM retired during shutdown") { await guest.code == 0 }
        // Wait for the controller to relinquish its slot before the stream observes closure.
        try await Controller.withMutations([member]) { _ in () }
        trace.reachedBoundary()
        writer.release()
        let code = await stream.value
        try await shutdown.value
        try #require(code == 1)
        try #require(try storage.result(id)?.code == code)
        try #require(await daemon.observeResult(id).code == code)
        trace.check("shutdown succeeded", expected: true, actual: io.disconnected)
        trace.check("late stops", expected: 0, actual: try app.interruptedStops().count)
        trace.check("manual stop", expected: false, actual: try #require(try app.load()).manuallyStopped)

        let after = FakeRuntime()
        let next = Daemon(home: home, runtime: after, catalog: await daemon.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        trace.check("cold launches", expected: 1, actual: await after.launchRequests)
        try await next.shutdown()
    }

    // A watchdog bounds a missing positive observation. Never use its expiry
    // as evidence that a forbidden operation did not occur.
    private func eventually(_ predicate: () async -> Bool) async -> Bool {
        do {
            try await waitFor("automatic progress", predicate)
            return true
        } catch { return false }
    }
}


extension LifecycleRegressionTests {
    private func isolatedMember(_ scenario: ObligationScenario, trace: inout RecordedTrace) async throws {
        let peer = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: peer))
        let online = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        let local = Spec(image: fixture.image, command: ["run"], restart: .always)
        var specs = ["app": online, "local": local]
        if scenario == .retiredSibling { specs["temp"] = local }
        try await send(.project(.up, specs, []), to: first)
        try await first.shutdown()

        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await peer.denyReservations(true)
        try await next.restore(StartupCleanup.run(in: home))
        if scenario == .retiredSibling { try await send(.project(.down, nil, ["temp"]), to: next) }
        let guest = try #require(await runtime.guests[Owner(project: "demo", service: "local")])
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))

        let files = try ContainerFiles(home: home, project: "demo", service: "local")
        let id = try #require(try files.load()?.id)
        let config = try files.directory.appendingPathComponent("config.json")
        let original = try Data(contentsOf: config)
        try Data().write(to: config)
        await peer.denyReservations(false)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        try #require(await next.isolation["demo"]?.permitted == ["app"])
        let member = try await next.workspace("demo").existing("local")

        switch scenario {
        case .missingMetadata:
            let db = home.appendingPathComponent("metadata.db")
            let backup = home.appendingPathComponent("saved.db")
            try FileManager.default.moveItem(at: db, to: backup)
            trace.reachedBoundary()
            let stop = await next.handle(fixture.request(.project(.stop, nil, ["local"])))
            trace.check("reported failure", expected: true, actual: stop.code != 0)
            trace.check("guest stopped", expected: true, actual: await guest.code == 0)
            trace.check("unsaved stop", expected: true, actual: await member.obligations.contains(.saveStop))

            if FileManager.default.fileExists(atPath: db.path) { try FileManager.default.removeItem(at: db) }
            try FileManager.default.moveItem(at: backup, to: db)
            try original.write(to: config)
            try await next.shutdown()
            trace.check("stop saved", expected: true, actual: try files.load()?.manuallyStopped == true)

        case .retiredSibling:
            let appGuest = try #require(await runtime.guests[fixture.owner])
            trace.reachedBoundary()
            let stop = await next.handle(fixture.request(.project(.stop, nil, [])))
            trace.check("exit code", expected: 0, actual: Int(stop.code))
            trace.check("local stopped", expected: true, actual: await guest.code == 0)
            trace.check("app stopped", expected: true, actual: await appGuest.code == 0)
            try original.write(to: config)
            try await next.shutdown()

        case .isolatedRetry:
            try original.write(to: config)
            let before = await runtime.launchRequests
            await guest.exit(7)
            try await clock.waitForAlarm(in: .milliseconds(100))
            trace.reachedBoundary()
            clock.advance(by: .milliseconds(100))
            try await waitFor("retry decision") {
                guard await !member.hasRestartDeadline else { return false }
                return await !next.isBusy(.project("demo"))
            }
            trace.check("new launches", expected: 0, actual: await runtime.launchRequests - before)
            trace.check("attempts", expected: 0, actual: try files.restartHistory(id).attempts)
            trace.check(
                "still isolated",
                expected: true,
                actual: await next.isolation["demo"]?.permitted == ["app"]
            )
            try await next.shutdown()
        default: throw Problem("Expected an isolation scenario")
        }
    }
}


extension LifecycleRegressionTests {
    private func resumeSavedExit(_ trace: inout RecordedTrace) async throws {
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let id = try #require(try app.load()?.id)

        let input = try #require(
            RecoveryScenario.required.first {
                $0.operation == .restart && $0.primary.effect == .activateRecord
                    && $0.primary.timing == .before && $0.secondary == nil
            }
        )
        let fault = try #require(try DatabaseFault(in: home, fault: input.primary))
        let result = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try fault.remove()
        try #require(fault.observed(result.stderr))
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))

        let exit = try #require(try app.restartHistory(id).unconsumed)
        try #require(exit.code == 1)
        try #require(try app.restartIntent(id) == .dispatched(exit.generation))
        await daemon.beginShutdown()
        let launches = await daemon.launches
        try await launches.close().drain().verifyOwner(launches)
        trace.reachedBoundary()

        let fresh = FakeRuntime()
        let restored = ManualClock()
        let next = Daemon(home: home, runtime: fresh, catalog: await daemon.catalog, clock: restored)
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        if await member.hasRestartDeadline {
            try await restored.waitForAlarm(in: .milliseconds(100))
            restored.advance(by: .milliseconds(100))
            try await waitFor("dispatch after restart") { await member.state == .running }
        }
        trace.check("cold launches", expected: 1, actual: await fresh.launchRequests)
        trace.check("attempts", expected: 1, actual: try app.restartHistory(id).attempts)
        trace.check("running", expected: true, actual: await member.state == .running)
        try await next.shutdown()
    }

    private func interruptReleaseRetry(_ trace: inout RecordedTrace) async throws {
        let net = RestorationPeer()
        let runtime = FakeRuntime(networkService: net)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let id = try #require(try app.load()?.id)
        let lease = try #require(try await net.perform(.inspect).leases[fixture.owner])
        var tracker = ObligationTracker<UUID, ContainerID>()
        try tracker.require(lease.id, by: id)

        await net.block(.release)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        let db = home.appendingPathComponent("metadata.db")
        let backup = home.appendingPathComponent("saved.db")
        try FileManager.default.moveItem(at: db, to: backup)
        clock.advance(by: .seconds(1))
        try await waitFor("retry opened the empty store") { FileManager.default.fileExists(atPath: db.path) }
        try await Controller.withMutations([member]) { _ in () }
        // A concurrent reopen can recreate metadata.db between unlink
        // and move. Replace the empty test store in a single filesystem step.
        try #require(rename(backup.path, db.path) == 0)
        trace.reachedBoundary()

        let pending = try app.pendingNetworkRelease(id)
        let status = try await daemon.health()
        let recorded = pending?.allocation == lease.id && pending?.instance == lease.instance
        // Publication to the shared scheduler crosses an actor boundary.
        let registered = (try? await clock.waitForAlarm(in: .seconds(1))) != nil
        let assessment = try tracker.assessRetry(
            lease.id,
            retained: recorded ? id : nil,
            scheduled: registered,
            reported: status.stdout.contains("demo: Pending")
        )
        trace.check("attempts", expected: 0, actual: pending?.attempts ?? -1)
        trace.checkRetry(assessment)

        clock.advance(by: .seconds(90))
        if assessment.scheduled {
            try await waitFor("resumed release") { try app.pendingNetworkRelease(id) == nil }
        }
        let snapshot = try await net.perform(.inspect)
        if snapshot.instance == lease.instance, snapshot.leases[fixture.owner] == nil,
            snapshot.bindings[fixture.owner] == nil
        {
            try tracker.resolve(lease.id, by: id)
        }
        trace.check("released", expected: true, actual: tracker.outstanding.isEmpty)
        trace.check("record cleared", expected: true, actual: try app.pendingNetworkRelease(id) == nil)
        try await daemon.shutdown()
    }

    private func interruptHostRetry(_ trace: inout RecordedTrace) async throws {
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

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        // The saved policy and target establish the obligation before the
        // restoring daemon has produced any in-memory retry or timer.
        let saved = try #require(try app.load())
        try #require(saved.boot.spec.restart == .always && !saved.manuallyStopped)
        let id = saved.id
        var tracker = ObligationTracker<ContainerID, Owner>()
        try tracker.require(id, by: fixture.owner)

        await net.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        let original = try #require(await next.hostRetries.entries[fixture.owner]?.attempt)
        try #require(original.target == id)
        let member = try await next.workspace("demo").existing("app")
        let before = await runtime.launchRequests

        await net.set(.define)
        clock.advance(by: .seconds(90))
        try await waitFor("definition reply lost") { await net.lostDefinitions == 1 }
        try await waitFor("host pass settled") { await next.recovery == nil }
        trace.reachedBoundary()

        let retained = await member.permitsRestoration(original) ? member.owner : nil
        let scheduled = await next.hostRetries.entries[fixture.owner]?.attempt == original
        let status = try await next.health()
        let assessment = try tracker.assessRetry(
            id,
            retained: retained,
            scheduled: scheduled,
            reported: status.stdout.contains("demo: Pending")
        )
        trace.checkRetry(assessment)

        if let entry = await next.hostRetries.entries[fixture.owner] {
            let delay = clock.now.duration(to: entry.deadline)
            try await clock.waitForAlarm(in: delay)
            clock.advance(by: delay)
            try await waitFor("resumed host allocation") { await member.state == .running }
        }
        if await member.state == .running, try app.load()?.id == id {
            try tracker.resolve(id, by: member.owner)
        }
        trace.check("recovered launches", expected: 1, actual: await runtime.launchRequests - before)
        trace.check("outstanding", expected: 0, actual: tracker.outstanding.count)
        try await next.shutdown()
    }
}


extension RecordedTrace {
    fileprivate mutating func checkRetry<Key, Holder>(_ assessment: ObligationTracker<Key, Holder>.Assessment)
    {
        check("owned", expected: true, actual: assessment.owned)
        check("scheduled", expected: true, actual: assessment.scheduled)
        check("reported", expected: true, actual: assessment.reported)
    }
}
