import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.timeLimit(.minutes(1)))
struct ResourceRetirementTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test(arguments: [false, true])
    func unverifiedStagingDirectorySurvivesStartup(replaced: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/reclamation/staging/replaced=\(replaced)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        let stage = files.root.appendingPathComponent(".creating-\(creation.id)")
        let manager = FileManager.default
        if replaced {
            _ = try await creation.advance(using: runtime)
            try manager.moveItem(at: stage, to: home.appendingPathComponent("original"))
        }
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let disk = stage.appendingPathComponent("rootfs.ext4")
        let contents = Data("unrelated".utf8)
        try contents.write(to: disk)
        for _ in 0..<2 {
            try StartupCleanup.run(in: home)
            try #require(manager.fileExists(atPath: disk.path))
            try #require(try Data(contentsOf: disk) == contents)
            try #require(try ContainerFiles.unindexedStorage(in: home)["@disk/\(creation.id)"] != nil)
        }
        try trial.finish(.passed)
    }

    @Test func aMismatchedDiskRegistrationCannotAuthorizePublication() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/reclamation/publication"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        while try files.db.read({ try $0.get(files.index) }) == nil {
            try #require(try await creation.advance(using: runtime))
        }
        let staged = files.root.appendingPathComponent(".creating-\(creation.id)")
        let prior = try StorageIdentity(in: staged)
        try files.db.update { rows in
            _ = try rows.change(
                "UPDATE disks SET directory='different' WHERE container_id=?",
                [creation.id.description]
            )
        }
        try StartupCleanup.run(in: home)
        try #require(
            try !ContainerFiles.isDirectory(files.root.appendingPathComponent(creation.id.description))
        )
        try #require(try StorageIdentity(in: staged) == prior)
        try trial.finish(.passed)
    }

    @Test func interruptedWriterCannotDiscardUnknownContents() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reclamation/staging/foreign"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        for _ in 0..<2 { _ = try await creation.advance(using: runtime) }
        let stage = files.root.appendingPathComponent(".creating-\(creation.id)")
        let prior = try StorageIdentity(in: stage)
        let foreign = stage.appendingPathComponent("unexpected")
        let content = Data("foreign".utf8)
        try content.write(to: foreign)

        try #require(throws: Problem.self) { try creation.resolveFailure() }
        try StartupCleanup.run(in: home)
        try #require(try StorageIdentity(in: stage) == prior)
        try #require(try Data(contentsOf: foreign) == content)
        try trial.finish(.passed)
    }

    @Test func retiredDiskRequiresOriginalOperation() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/reclamation/diskOperation"])
        let suite = RetirementJournalTests()
        let home = suite.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let journal = RetirementJournal(home: home)
        let entry = try await suite.retire(files, using: FakeRuntime())
        let key = entry.resourceKey
        let stale = RetiredDiskKey(
            owner: key.owner,
            project: key.project,
            id: key.id,
            operation: TransactionID()
        )

        try #require(throws: Problem.self) { try journal.reclaim(stale, automatic: true) }
        try #require(try journal.pending() == [entry])
        try journal.reclaim(key, automatic: true)
        try journal.reclaim(key, automatic: true)
        try #require(try journal.pending().isEmpty)
        try trial.finish(.passed)
    }

    @Test func aSubnetReceiptCannotFollowAReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/reclamation/subnetOwner"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try NetworkReservationStore(files).save(
            NetworkReservations([:], unattached: [RecoveryContractTests().lan])
        )
        try NetworkReservationStore.clear(in: home, project: files.project)
        let prior = try #require(try files.pendingRelease())
        let proof = ReleaseCompletion(project: files.project, release: prior)
        let owner = DeclarationRelease(
            driver: files.retirement(prior, using: FakeRuntime().networkService)
        )
        let next = SubnetRelease(id: prior.id, owner: ProjectID())
        try files.db.update { try $0.saveEvidence(files.retirement, next) }

        try await #require(throws: Problem.self) {
            try await owner.converge(on: ResourceQueue(), as: .networkRelease(prior))
        }
        try #require(throws: Problem.self) {
            try files.reserveRelease(prior, under: NetworkDispatch(automatic: true, clock: ContinuousClock()))
        }
        try #require(throws: Problem.self) { try files.finishRelease(proof) }
        try #require(try files.pendingRelease() == next)
        try trial.finish(.passed)
    }
}


private actor RetirementPeer: NetworkService {
    let manager = FakeRuntime().networks
    private var blocked = false
    private(set) var releaseSends = 0
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: Bool { gate != nil }
    private var paused = false
    func interrupt() { blocked = true }
    func resume() {
        gate?.resume()
        gate = nil
    }
    func recover() {
        blocked = false
        resume()
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .commit where blocked:
            if !paused {
                paused = true
                await withCheckedContinuation { gate = $0 }
            }
            return try await manager.perform(.inspect)
        case .release where blocked:
            releaseSends += 1
            throw Problem("Release unavailable")
        default:
            return try await manager.perform(command)
        }
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true], [false, true])
    func reclamationDuringNetworkConfirmation(loseDiskReceipt: Bool, exhausted: Bool) async throws {
        let phase = exhausted ? "transferred" : "confirmation"
        let trial = try Evidence.Trial(["boundary/executed/reclamation/\(phase)/lost=\(loseDiskReceipt)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetirementPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let file = try app
        let id = try #require(try file.load()?.id)
        let lease = try #require(try file.heldAllocation(id))
        let member = try await daemon.workspace("demo").existing("app")
        if exhausted {
            await peer.interrupt()
            try #require(await daemon.handle(fixture.request(.project(.stop, nil, []))).code == 2)
            for delay in [1, 3, 10] {
                try await clock.waitForAlarm(in: .seconds(delay))
                clock.advance(by: .seconds(delay))
            }
            try await waitFor("exhausted lease") { await peer.releaseSends == 4 }
            try #require(try file.pendingNetworkRelease(id)?.attempts == 3)
        }
        let fault = loseDiskReceipt ? try WriteInterruption(in: home, diskCleanup: .before) : nil

        await peer.interrupt()
        defer { Task { await peer.recover() } }
        let down = Task { await daemon.handle(fixture.request(.project(.down, nil, []))) }
        try await waitFor("commit paused") { await peer.waiting }
        let pending = try #require(try file.pendingOperation())
        try #require(pending.committed && pending.change.removing == [lease])
        try #require(try file.heldAllocation(id) == nil)
        try #require(await member.isRetired)
        let journal = RetirementJournal(home: home)
        // Neither independent owner is required to win the race. Both
        // must make progress before the network response is released.
        try await waitFor("disk moved while network confirmation remains paused") {
            try !ContainerFiles.isDirectory(file.root.appendingPathComponent(id.description))
                && journal.pending().map(\.id) == (loseDiskReceipt ? [id] : [])
        }
        try #require(await peer.waiting)
        try #require(try !ContainerFiles.isDirectory(file.root.appendingPathComponent(id.description)))
        try #require(try journal.pending().map(\.id) == (loseDiskReceipt ? [id] : []))

        await peer.resume()
        let result = await down.value
        try #require(result.code == 2, "\(result.stderr)")
        try #require(try file.pendingOperation()?.change.id == pending.change.id)
        try fault?.remove()
        await peer.recover()
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations([pending.change.id])
        try await waitFor("disk reclaimed") { try journal.pending().isEmpty }
        try #require(try file.pendingOperation() == nil)
        try #require(try await peer.perform(.inspect).leases[fixture.owner] == nil)
        try #require(await runtime.launchRequests == 1)
        if exhausted { try #require(await peer.releaseSends == 4) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func durableScanRechecksAnAllocationWhoseIndexWasUnreadable() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetirementPeer()
        let clock = ManualClock()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let files = try app
        let id = try #require(try files.load()?.id)
        let lease = try #require(try files.heldAllocation(id))
        let key = try AllocationKey(lease, for: id)
        await peer.interrupt()
        try #require(await daemon.handle(fixture.request(.project(.stop, nil, []))).code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        let scheduler = try #require(await daemon.reviews)
        await scheduler.replace(.container(fixture.owner, id), at: nil)
        try await waitFor("original wakeup removed") { clock.pending == 0 }

        let saved = try #require(try files.db.read { try $0.data(files.index) })
        try files.db.update { try $0.write(files.index, Data()) }
        let target = ReconciliationTarget.unverifiedAllocation(key)
        let discovered = await daemon.discoverWork(.durable)
        #expect(discovered.contains(target))
        #expect(!discovered.contains(.allocation(key)))
        await peer.recover()
        _ = await daemon.review(target)
        #expect(clock.pending == 0)
        #expect(try await peer.perform(.inspect).leases[fixture.owner] == lease)

        try files.db.update { try $0.write(files.index, saved) }
        _ = await daemon.review(target)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await waitFor("revalidated return") { try files.heldAllocation(id) == nil }
        try await daemon.shutdown()
    }

    @Test func reclamationRediscoveredByLease() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reclamation/allocation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetirementPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let file = try app
        let id = try #require(try file.load()?.id)
        let original = try #require(try file.heldAllocation(id))
        let target = ReconciliationTarget.allocation(try AllocationKey(original, for: id))
        try #require(await !daemon.discoverWork(.durable).contains(target))
        await peer.interrupt()
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(stop.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))
        let scheduler = try #require(await daemon.reviews)
        await scheduler.replace(.container(fixture.owner, id), at: nil)
        try await waitFor("notice dropped") { clock.pending == 0 }
        try #require(await daemon.discoverWork(.durable).contains(target))

        await peer.recover()
        _ = await daemon.review(target)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await waitFor("allocation released") { try file.heldAllocation(id) == nil }
        try #require(await !daemon.discoverWork(.durable).contains(target))
        try await send(.project(.start, nil, []), to: daemon)
        let next = try #require(try file.heldAllocation(id))
        try #require(next != original)
        _ = await daemon.review(target)
        try #require(try file.heldAllocation(id) == next)
        try #require(try await peer.perform(.inspect).leases[fixture.owner] == next)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func reclamationIsolatesDamagedAllocation(detached: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/reclamation/isolation/detached=\(detached)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetirementPeer()
        let clock = ManualClock()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
        let specs = ["app": fixture.connected, "peer": fixture.connected]
        try await send(.project(.up, specs, []), to: daemon)
        let file = try app
        let other = try ContainerFiles(home: home, project: file.project, service: "peer")
        let id = try #require(try file.load()?.id)
        let sibling = try #require(try other.load()?.id)
        let first = try #require(try file.db.read { try $0.allocation(for: id) })
        let second = try #require(try other.heldAllocation(sibling))
        await peer.interrupt()
        for name in ["app", "peer"] {
            let output = await daemon.handle(fixture.request(.project(.stop, nil, [name])))
            try #require(output.code == 2)
        }

        try file.db.update { rows in
            if detached {
                try rows.change(
                    "UPDATE records SET container_id=? WHERE namespace=? AND key=?",
                    [sibling.description, first.key.namespace, first.key.name]
                )
            } else {
                try rows.write(first.key, Data("invalid".utf8))
            }
        }
        let inventory = try LocalStorage(home: home).networkCleanup()
        let healthy = try AllocationKey(second, for: sibling)
        try #require(inventory.allocations == [healthy])
        try #require(!inventory.issues.isEmpty)
        try #require(await daemon.discoverWork(.durable).contains(.allocation(healthy)))

        await peer.recover()
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await waitFor("sibling released") { try other.heldAllocation(sibling) == nil }
        try #require(try await peer.perform(.inspect).leases[fixture.owner] == first.lease)
        try file.db.update { try $0.put(first.key, first) }
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(try file.heldAllocation(id) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func lateGroupCompletionUsesCurrentReceipts() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/releaseBeforePeer"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetirementPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected, "b": fixture.offline], []), to: daemon)
        let file = try app
        let disk = try #require(try file.load()?.id)
        let guest = try #require(await runtime.guests[Owner(project: "demo", service: "b")])
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await guest.pauseBeforeStop { for await _ in release.stream {} }
        await peer.interrupt()
        let group = Task { await daemon.handle(fixture.request(.project(.stop, nil, []))) }
        try await clock.waitForAlarm(in: .seconds(1))
        await peer.recover()
        clock.advance(by: .seconds(1))
        try await waitFor("release before b stops") { try file.heldAllocation(disk) == nil }
        try #require(await guest.code == nil)
        release.continuation.finish()
        let result = await group.value
        let id = try #require(result.operationID)
        let store = LocalStorage(home: home)
        try #require(result.code == 0 && result.stderr.isEmpty)
        try #require(try store.result(id)?.outcomes == ["app": .achieved, "b": .achieved])
        try #require(try store.result(id)?.code == 0)
        try #require(try store.pendingRequest(id) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func lostStopProgressCannotAuthorizeColdLaunch() async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/missingStop"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let prior = try await fixture.setup(runtime)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: prior)
        try await prior.shutdown()

        let file = try app
        let record = try #require(try file.load())
        let store = LocalStorage(home: home)
        let snapshot = try store.stopSnapshot(project: "demo")
        let stop = OperationRequest(
            id: UUID(),
            input: fixture.request(.project(.stop, nil, ["app"])),
            action: .stop,
            membership: snapshot.membership,
            targets: ["app"],
            expectedRevisions: snapshot.revisions,
            expires: .distantFuture
        )
        _ = try file.recordStops([record], including: nil, request: stop)
        try file.db.update { try $0.write(file.stops, nil) }
        let next = try await fixture.setup(runtime)
        try #require(await runtime.launchRequests == 1)
        try #require(try store.result(stop.id)?.code != 0)
        try #require(throws: Problem.self) { try file.verifiedStops() }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func alteredBoundaryCannotTruncateOrExposeLogs(missing: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/logIdentity/\(missing)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let file = try app
        let record = try #require(try file.load())
        let key = LogCheckpoint.key(record.id)
        try file.checkpointLogs(record)
        let old = try #require(try file.db.read { try $0.data(key) })
        try file.restoreLogs(record.id)
        let log = try file.directory.appendingPathComponent("stdout.log")
        try Data("published".utf8).write(to: log)
        try file.checkpointLogs(record)
        let current = try #require(try file.db.read { try $0.data(key) })
        let output = try FileHandle(forWritingTo: log)
        try output.seekToEnd()
        try output.write(contentsOf: Data("unpublished".utf8))
        try output.close()

        try file.db.update { try $0.write(key, missing ? nil : old) }
        try #require(throws: Problem.self) { try file.restoreLogs(record.id) }
        try #require(throws: Problem.self) { try file.openLogs() }
        try #require(try String(contentsOf: log, encoding: .utf8) == "publishedunpublished")
        try file.db.update { try $0.write(key, current) }
        try file.restoreLogs(record.id)
        try #require(try String(contentsOf: log, encoding: .utf8) == "published")
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func lostRetirementCannotConfirmFullDown() async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/missingRetirement"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: ManualClock())
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(
            .up,
            specs: ["app": fixture.offline],
            selected: [],
            source: .compose(unattached: [fixture.lan])
        )
        let file = try app
        try file.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER lose_release AFTER UPDATE OF committed ON operations
                WHEN NEW.committed=1 BEGIN DELETE FROM records WHERE namespace='retiring-subnets'; END
                """
            )
        }
        let result = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code != 0)
        try #require(throws: Problem.self) { try file.pendingRelease() }
        try #require(await !peer.reserved.isEmpty)
        try #require(try file.projectIdentity() != nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
