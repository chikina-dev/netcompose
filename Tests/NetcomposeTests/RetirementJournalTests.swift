import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RetirementJournal {
    /// Storage-level tests still have to supply a real accepted removal.
    /// Only the fixture constructs the request, never the authorization row.
    private func withPermission<T>(
        _ key: RetiredDiskKey,
        automatic: Bool,
        clock: any LifecycleClock,
        perform: (RetirementJournal, DiskReclamationPermit) throws -> T
    ) throws -> T {
        let home = root.deletingLastPathComponent()
        let timed = RetirementJournal(home: home, clock: clock)
        if automatic { return try perform(timed, .automatic) }
        let name = key.owner.service
        let service = try ContainerFiles(home: home, project: key.owner.project, service: name)
        let original = try service.membership()
        let revision = try db.read { try $0.get(service.index)?.commandRevision }
        let input = Request(project: key.owner.project, service: "", command: .project(.down, nil, [name]))
        let issuer = RemovalIssuer()
        let request = OperationRequest(
            id: UUID(),
            input: input,
            action: .down,
            membership: original,
            targets: [name],
            expectedRevisions: [name: revision ?? 0],
            expires: Date().addingTimeInterval(30),
            removal: issuer
        )
        let images = try ImageRemovalJournal.Intake.observe(request, in: home)
        try db.update { try service.admit(request, images: images, in: $0) }
        defer { _ = try? LocalStorage(home: home).capture(request.id, response: nil) }
        return try perform(timed, .accepted(request.id, issuer: issuer))
    }

    func claim(
        _ entry: DiskRetirement,
        automatic: Bool,
        clock: any LifecycleClock = ContinuousClock()
    ) throws -> DiskRetirement? {
        try withPermission(entry.resourceKey, automatic: automatic, clock: clock) {
            try $0.claim(entry, under: $1)
        }
    }

    func purge(_ entry: DiskRetirement, automatic: Bool, clock: any LifecycleClock = ContinuousClock()) throws
    {
        try reclaim(entry.resourceKey, automatic: automatic, clock: clock)
    }

    func reclaim(_ key: RetiredDiskKey, automatic: Bool, clock: any LifecycleClock = ContinuousClock()) throws
    {
        try withPermission(key, automatic: automatic, clock: clock) { try $0.reclaim(key, under: $1) }
    }

    /// A fixture expecting a clean journal must not accept a missing receipt as empty.
    func pending() throws -> [DiskRetirement] {
        let snapshot = try inventory()
        if let damage = snapshot.damaged.values.first { throw damage }
        return snapshot.verified
    }
}


@Suite struct RetirementJournalTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let spec = Spec(image: "app", command: ["run"])
    private var journal: RetirementJournal { RetirementJournal(home: home) }

    func moveDisk(_ files: ContainerFiles, using runtime: FakeRuntime) async throws -> DiskRetirement {
        let controller = try Controller(files: files, runtime: runtime)
        try await controller.apply(.up, spec: spec)
        try await controller.apply(.stop)
        let record = try #require(try files.load())
        let transaction = NetworkChange(project: files.project, requests: [:])
        _ = try files.begin(transaction, deleting: [files.service: record.id], declaration: nil)
        let evidence = try await controller.stoppedTarget(for: transaction.id)
        try files.decide(transaction.id, stopped: [evidence], activating: [], leases: [:], declaration: nil)
        try files.simulateCompletion(transaction.id)
        let receipt = try #require(try journal.pending().first { $0.id == record.id })
        let removal = DeletionDecision(receipt)
        _ = try removal.retire(in: files.root)
        return receipt
    }

    func retire(_ files: ContainerFiles, using runtime: FakeRuntime) async throws -> DiskRetirement {
        let intent = try await moveDisk(files, using: runtime)
        return try journal.move(intent)
    }

    @Test func anOlderDetailCannotRestoreThePurgeBudget() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/retirementWindow"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await retire(files, using: FakeRuntime())
        let folder = files.root.appendingPathComponent(".deleting-\(receipt.id)")
        let clock = ManualClock()
        let first = try #require(try journal.claim(receipt, automatic: true, clock: clock))
        for delay in [3, 10] {
            clock.advance(by: .seconds(delay))
            _ = try #require(try journal.claim(receipt, automatic: true, clock: clock))
        }
        let last = try #require(try journal.pending().first)
        try #require(last.attempts.exhausted)
        try files.db.update { try $0.put(first.key, first) }
        clock.advance(by: .seconds(60))
        try #require(throws: Problem.self) {
            try journal.reclaim(first.resourceKey, automatic: true, clock: clock)
        }
        try #require(try StorageIdentity(in: folder) == receipt.storage)
        try files.db.update { try $0.put(last.key, last) }
        try journal.reclaim(last.resourceKey, automatic: false, clock: clock)
        try #require(try journal.pending().isEmpty)
        try trial.finish(.passed)
    }

    @Test func aCompletedPurgeCannotBeMistakenForALostReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/retirementScan"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let original = try await retire(files, using: FakeRuntime())
        let observed = try RetirementInventory.trashNames(in: files.root)
        let name = original.id.description
        try #require(observed.contains(name))

        try journal.reclaim(original.resourceKey, automatic: false)
        func finishScan() throws -> RetirementInventory {
            var scan = try files.db.read { try RetirementInventory.read(in: $0, trash: observed, home: home) }
            scan.observe(in: files.root)
            return scan
        }
        try #require(try finishScan().isEmpty)

        let foreign = files.root.appendingPathComponent(".deleting-\(name)")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        try #require(try finishScan().damaged[name] != nil)
        try #require(try ContainerFiles.isDirectory(foreign))
        try trial.finish(.passed)
    }

    @Test func cleanupExcludesOnlyTheOriginalDiskAcrossStores() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let old = try await retire(files, using: FakeRuntime())
        let next = try await retire(files, using: FakeRuntime())
        let ready = DispatchSemaphore(value: 0)
        let finished = AsyncStream<Void>.makeStream()
        let other = RetirementJournal(home: home)

        try DiskExclusion.withLocks([old.id, old.id]) {
            // The conflicting owner must run even when the test executor
            // has saturated the cooperative pool with DB readers.
            Thread.detachNewThread {
                ready.signal()
                defer { finished.continuation.finish() }
                do { try other.reclaim(old.resourceKey, automatic: true) } catch {
                    Issue.record("Failed to reclaim original disk: \(error)")
                }
            }
            try #require(ready.wait(timeout: .now() + 5) == .success)
            // A different disk with the same service name can finish while
            // the earlier owner retains its slot and no DB write lock.
            try journal.reclaim(next.resourceKey, automatic: true)
            try #require(try journal.pending() == [old])
            try #require(try journal.observe(old) == .retired)
        }
        for await _ in finished.stream {}
        try #require(try journal.pending().isEmpty)
    }


    @Test func retryingAMoveReceiptDoesNotSpendTheUnlinkBudget() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let moved = try await moveDisk(files, using: FakeRuntime())
        let clock = ManualClock()
        let fault = try WriteInterruption(beforeMoveReceipt: home)
        for _ in 0..<4 {
            let error = try #require(throws: Problem.self) {
                try journal.purge(moved, automatic: true, clock: clock)
            }
            try #require(fault.observed(error.description))
            try #require(try journal.pending() == [moved])
            clock.advance(by: .seconds(30))
        }
        try fault.remove()
        try journal.purge(moved, automatic: true, clock: clock)
        try #require(try journal.pending().isEmpty)
    }


    @Test func automaticPurgeHonorsTheOriginalDeadlineAcrossRestart() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let entry = try await retire(files, using: runtime)
        let clock = ManualClock()

        let first = try #require(try journal.claim(entry, automatic: false, clock: clock))
        #expect(first.attempts.retryAt == clock.wallNow.addingTimeInterval(1))
        clock.advance(by: .seconds(1))
        let charged = try #require(try journal.claim(first, automatic: true, clock: clock))
        #expect(charged.attempts.started == 1)
        #expect(charged.attempts.retryAt == clock.wallNow.addingTimeInterval(3))
        #expect(throws: PendingDiskRemoval.self) {
            try journal.claim(first, automatic: true, clock: clock)
        }
        #expect(try journal.pending() == [charged])

        let fresh = ManualClock(wallNow: clock.wallNow.addingTimeInterval(2))
        let catalog = try await RecoveryContractTests().makeCatalog(in: home)
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog, clock: fresh)
        try await daemon.restore(StartupCleanup.run(in: home))
        try await fresh.waitForAlarm(in: .seconds(1))
        _ = await daemon.review(.retirement(charged.resourceKey))
        #expect(try journal.pending() == [charged])

        fresh.advance(by: .seconds(1))
        try await LifecycleRegressionTests().waitFor("due disk reclaimed") { try journal.pending().isEmpty }
        try await daemon.shutdown()
    }


    @Test(arguments: [false, true])
    func activeMembershipBlocksInterruptedRemoval(hasDecisionID: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/retirement/contradiction/id=\(hasDecisionID) -> preserve assigned disk"
        ])
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let launch = fixture.request(.project(.up, ["app": fixture.offline], []))
        try #require(await first.handle(launch).code == 0)
        try await first.shutdown()

        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let folder = try files.directory
        let disk = folder.appendingPathComponent("rootfs.ext4")
        let bytes = try Data(contentsOf: disk)
        let original = try StorageIdentity(in: folder)
        let id = try #require(try files.load()?.id)
        try #require(try files.membership()?["app"].id == id)

        try files.db.update { rows in
            var intent = try #require(try rows.get(files.index))
            intent.deleting = true
            intent.deletionID = hasDecisionID ? TransactionID() : nil
            try rows.put(files.index, intent)
        }
        let corrupted = try files.db.read { try $0.get(files.index) }
        let next = Daemon(home: fixture.home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: fixture.home))
        try #require(try StorageIdentity(in: folder) == original)
        try #require(try Data(contentsOf: disk) == bytes)
        try #require(try files.db.read { try $0.get(files.index) } == corrupted)
        try #require(try RetirementJournal(home: fixture.home).pending().isEmpty)
        try #require(await next.isolated["demo"] != nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func movedDiskStillRequiresItsOriginalRemovalDecision() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/retirement/missingDecision -> no synthetic receipt"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let intent = try await moveDisk(files, using: FakeRuntime())
        let trash = files.root.appendingPathComponent(".deleting-\(intent.id)")
        // Losing the operation binding on just one side cannot grant an unlink.
        let other = TransactionID()
        _ = try files.db.update {
            try $0.change(
                "UPDATE retirements SET operation_id=? WHERE id=?",
                [other.description, intent.id.description]
            )
        }
        try #require(throws: Problem.self) { try journal.purge(intent, automatic: true) }
        let inventory = try journal.inventory()
        try #require(inventory.verified.isEmpty && inventory.damaged[intent.id.description] != nil)
        try #require(try files.db.read { try $0.get(intent.key) } == intent)
        try #require(try StorageIdentity(in: trash) == intent.storage)

        _ = try files.db.update {
            try $0.change(
                "UPDATE retirements SET operation_id=? WHERE id=?",
                [intent.operation.description, intent.id.description]
            )
        }
        try journal.purge(intent, automatic: false)
        try #require(try !ContainerFiles.isDirectory(trash))
        try trial.finish(.passed)
    }

    @Test func retirementReceiptCannotOverrideReappearingMembership() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/retirement/conflictingReceipt -> keep quarantined bytes"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let retired = try await retire(files, using: FakeRuntime())
        let trash = files.root.appendingPathComponent(".deleting-\(retired.id)")
        let current = try #require(try files.db.read { try $0.get(files.projectKey) })
        var conflicting = current
        conflicting.inventory?.containers["app"] = retired.id
        try #require(conflicting != current)
        try files.db.update { try $0.put(files.projectKey, conflicting) }

        try #require(throws: (any Error).self) { try journal.purge(retired, automatic: true) }
        try #require(try StorageIdentity(in: trash) == retired.storage)
        try #require(try journal.pending() == [retired])

        try files.db.update { try $0.put(files.projectKey, current) }
        try journal.purge(retired, automatic: false)
        try #require(try !ContainerFiles.isDirectory(trash))
        try trial.finish(.passed)
    }

    @Test func oldCleanupCannotReachAReusedServiceName() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/retirement -> two old disks cannot reach replacement"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "web")
        let runtime = FakeRuntime()
        let first = try await retire(files, using: runtime)
        let second = try await retire(files, using: runtime)
        try #require(try journal.pending().count == 2)

        let current = try Controller(files: files, runtime: runtime)
        try await current.apply(.up, spec: spec)
        let active = try #require(try files.load())
        try #require(first.id != second.id && second.id != active.id)

        try journal.purge(second, automatic: true)
        try journal.purge(first, automatic: true)
        try journal.purge(second, automatic: true)
        try #require(try journal.pending().isEmpty)
        try #require(try files.load() == active)
        try #require(await current.state == .running)
        try await current.apply(.down)
        try trial.finish(.passed)
    }


    @Test func replacementInRetirementDirectoryIsQuarantined() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/retirement -> isolate substituted disk"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "web")
        let retired = try await retire(files, using: FakeRuntime())
        let folder = files.root.appendingPathComponent(".deleting-\(retired.id)")
        let disk = folder.appendingPathComponent("rootfs.ext4")
        let original = folder.appendingPathComponent("original")
        try FileManager.default.moveItem(at: disk, to: original)
        let data = Data("replacement".utf8)
        try data.write(to: disk)

        try #require(throws: PendingDiskRemoval.self) { try journal.purge(retired, automatic: true) }
        let quarantined = try #require(try journal.pending().first)
        try #require(quarantined.quarantined)
        try journal.purge(quarantined, automatic: true)
        try #require(try Data(contentsOf: disk) == data)
        try #require(try journal.pending() == [quarantined])
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: RecoveryScenario.Timing.allCases)
    func failedBootCanResumeAfterTheIndexWriteFails(_ timing: RecoveryScenario.Timing) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let fault = try #require(
            RecoveryScenario.required.first {
                $0.primary.effect == .forgetDisk && $0.primary.timing == timing
            }
        )
        let trigger = try #require(try DatabaseFault(in: home, fault: fault.primary))
        let broken = Spec(image: image, command: ["fail-boot"])
        let failed = await daemon.handle(request(.project(.up, ["app": broken], [])))
        try trigger.remove()
        try #require(trigger.observed(failed.stderr))
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let stored = try files.inspect()
        try #require(stored.kind == .blocked && stored.removing)
        let old = try #require(stored.record?.id)
        try #require(throws: Problem.self) { try files.load() }

        let down = await daemon.handle(request(.project(.down, nil, [])))
        try #require(down.code == 0, "\(down.stderr)")
        try #require(try files.inspect().kind == .absent)
        let retry = await daemon.handle(request(.project(.up, ["app": offline], [])))
        try #require(retry.code == 0, "\(retry.stderr)")
        let next = try #require(try files.load()?.id)
        #expect(next != old)
        try await daemon.shutdown()
    }
}
