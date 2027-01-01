import Darwin
import Domain
import Foundation
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.serialized, .timeLimit(.minutes(1)))
struct StorageBoundaryTests {
    @Test(arguments: StorageBoundary.allCases)
    func storageHandoff(_ scenario: StorageBoundary) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        switch scenario {
        case .unexpectedLeaf, .symlink, .wrongConfig, .duplicatePath, .missingConfig, .partialUnlink,
            .missingDetail:
            try await RetirementJournalTests().verifyLocation(scenario)
        case .reservationFailed, .replacement, .sharedDeadline, .shutdown, .exhausted, .lostNotice:
            try await RetirementJournalTests().verifyDeadline(scenario)
        case .serviceBinding, .diskBinding, .changedCopy, .newSource, .sourceLock, .changeDuringCleanup:
            try MigrationCleanupTests().resumeCleanup(scenario)
        case .finishedMove:
            try await RetirementJournalTests().repeatMovedRetirement()
        }
        try trial.finish(.passed)
    }
}


extension RetirementJournalTests {
    fileprivate func verifyLocation(_ scenario: StorageBoundary) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await retire(files, using: FakeRuntime())
        let journal = RetirementJournal(home: home)
        let live = files.root.appendingPathComponent(receipt.id.description)
        let trash = files.root.appendingPathComponent(".deleting-\(receipt.id)")
        let disk = trash.appendingPathComponent("rootfs.ext4")
        let config = trash.appendingPathComponent("config.json")
        let saved = try Data(contentsOf: config)
        let foreign = home.appendingPathComponent("foreign")
        let note = Data("keep".utf8)
        try note.write(to: foreign)
        let restore: () throws -> Void

        switch scenario {
        case .unexpectedLeaf:
            let extra = trash.appendingPathComponent("unrelated")
            try note.write(to: extra)
            restore = {
                try #require(try Data(contentsOf: extra) == note)
                try fm.removeItem(at: extra)
            }
        case .symlink:
            let link = trash.appendingPathComponent("stdout.log")
            if fm.fileExists(atPath: link.path) { try fm.removeItem(at: link) }
            try fm.createSymbolicLink(at: link, withDestinationURL: foreign)
            restore = {
                try #require(try fm.destinationOfSymbolicLink(atPath: link.path) == foreign.path)
                try fm.removeItem(at: link)
            }
        case .wrongConfig:
            var changed = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
            changed["service"] = "successor"
            try JSONSerialization.data(withJSONObject: changed).write(to: config)
            restore = { try saved.write(to: config) }
        case .missingConfig:
            let original = home.appendingPathComponent("original-config")
            try fm.moveItem(at: config, to: original)
            restore = {
                try saved.write(to: config)
                try #require(try journal.observe(receipt) == .conflict)
                try #require(throws: PendingDiskRemoval.self) {
                    try journal.purge(receipt, automatic: false)
                }
                try #require(try Data(contentsOf: config) == saved)
                try #require(try StorageIdentity(in: trash) == receipt.storage)
                try fm.removeItem(at: config)
                try fm.moveItem(at: original, to: config)
            }
        case .duplicatePath:
            try fm.createDirectory(at: live, withIntermediateDirectories: false)
            restore = { try fm.removeItem(at: live) }
        case .partialUnlink:
            try fm.removeItem(at: disk)
            try #require(try journal.observe(receipt) == .retired)
            try journal.purge(receipt, automatic: true)
            try #require(try journal.observe(receipt) == .complete)
            try #require(try !ContainerFiles.isDirectory(trash))
            return
        case .missingDetail:
            try fm.removeItem(at: trash)
            try files.db.update { try $0.put(receipt.key, nil) }
            try #require(try journal.observe(receipt) == .conflict)
            try #require(throws: Problem.self) { try journal.purge(receipt, automatic: true) }
            try #require(try journal.inventory().damaged[receipt.id.description] != nil)
            try files.db.update { try $0.put(receipt.key, receipt) }
            try journal.purge(receipt, automatic: false)
            try #require(try journal.observe(receipt) == .complete)
            return
        default: throw Problem("Unexpected location")
        }

        try #require(try journal.observe(receipt) == .conflict)
        let store = LocalStorage(home: home)
        try #require(try store.unindexedStorage()["@disk/\(receipt.id)"] != nil)
        try #require(try store.retirements().first?.canRetry == false)
        try #require(throws: PendingDiskRemoval.self) { try journal.purge(receipt, automatic: true) }
        let blocked = try #require(try journal.pending().first)
        try #require(blocked.quarantined && blocked.attempts.started == 0)
        try #require(try StorageIdentity(in: trash) == receipt.storage)
        try #require(try Data(contentsOf: foreign) == note)

        try restore()
        try journal.purge(receipt, automatic: false)
        try #require(try journal.pending().isEmpty)
        try #require(try !ContainerFiles.isDirectory(trash))
    }


    fileprivate func verifyDeadline(_ scenario: StorageBoundary) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let catalog = try await RecoveryContractTests().makeCatalog(in: home)
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let journal = RetirementJournal(home: home)
        let entry = try await retire(files, using: FakeRuntime())
        let trash = files.root.appendingPathComponent(".deleting-\(entry.id)")
        let target = ReconciliationTarget.retirement(entry.resourceKey)
        let test = LifecycleRegressionTests()

        await daemon.scheduleRetirement(entry.resourceKey)
        try await clock.waitForAlarm(in: .seconds(1))
        switch scenario {
        case .reservationFailed:
            try files.db.update {
                try $0.execute(
                    """
                    CREATE TRIGGER deny_budget BEFORE INSERT ON records
                    WHEN NEW.namespace='retired-disks'
                    BEGIN SELECT RAISE(ABORT, 'reservation unavailable'); END
                    """
                )
            }
            for _ in 0..<3 {
                clock.advance(by: .seconds(1))
                try await clock.waitForAlarm(in: .seconds(1))
                try #require(try journal.pending() == [entry])
                try #require(try StorageIdentity(in: trash) == entry.storage)
            }
            try files.db.update { try $0.execute("DROP TRIGGER deny_budget") }
            clock.advance(by: .seconds(1))

        case .replacement:
            var replacement = DiskRetirement(
                project: entry.project,
                service: entry.service,
                id: entry.id,
                projectID: entry.projectID,
                operation: TransactionID(),
                storage: entry.storage,
                attempts: RecoveryAttempts(),
                configurationDigest: entry.configurationDigest
            )
            _ = try replacement.recordLocation(in: files.root)
            try files.db.update { rows in
                try rows.change(
                    "UPDATE retirements SET operation_id=? WHERE id=?",
                    [replacement.operation.description, entry.id.description]
                )
                try rows.put(entry.key, replacement)
            }
            clock.advance(by: .seconds(1))
            try await test.waitFor("stale retirement discarded") {
                await daemon.retirementDeadlines[entry.id] == nil
            }
            try #require(await daemon.review(target) == nil)
            try #require(await daemon.retirementDeadlines[entry.id] == nil)
            try #require(try journal.pending() == [replacement])
            try #require(try StorageIdentity(in: trash) == entry.storage)
            try journal.purge(replacement, automatic: false)

        case .sharedDeadline:
            let peer = try ContainerFiles(home: home, project: "other", service: "app")
            let other = try await retire(peer, using: FakeRuntime())
            await daemon.scheduleRetirement(other.resourceKey)
            await daemon.scheduleRetirement(entry.resourceKey)
            try #require(await daemon.retirementDeadlines.count == 2)
            try #require(clock.pending == 1)
            clock.advance(by: .seconds(1))

        case .shutdown:
            try await daemon.shutdown()
            clock.advance(by: .seconds(30))
            try #require(clock.pending == 0)
            try #require(try journal.pending() == [entry])
            try #require(try StorageIdentity(in: trash) == entry.storage)
            return

        case .exhausted:
            // Exhaust the first two physical attempts before the final
            // unlink succeeds. Only the metadata write should be retried.
            let earlier = ManualClock(wallNow: clock.wallNow.addingTimeInterval(-12))
            _ = try #require(try journal.claim(entry, automatic: true, clock: earlier))
            earlier.advance(by: .seconds(3))
            _ = try #require(try journal.claim(entry, automatic: true, clock: earlier))
            let fault = try WriteInterruption(in: home, diskCleanup: .before)
            clock.advance(by: .seconds(1))
            try await clock.waitForAlarm(in: .seconds(1))
            try #require(try journal.pending().first?.attempts.started == 3)
            try #require(try journal.observe(entry) == .unlinked)
            try #require(await daemon.discoverWork(.durable).contains(target))
            try fault.remove()
            clock.advance(by: .seconds(1))

        case .lostNotice:
            await daemon.reviews?.replace(target, at: nil)
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(30))

        default: throw Problem("Unexpected retirement retry")
        }

        try await test.waitFor("retirement confirmed") { try journal.pending().isEmpty }
        try #require(try !ContainerFiles.isDirectory(trash))
        try await daemon.shutdown()
        try #require(clock.pending == 0)
    }
}


/// Change a verified copy after the first source has gone, before unlinking
/// the corresponding source disk. This exercises the per-file boundary.
private struct ChangeDuringCleanup: MigrationTransfers {
    let destination: URL
    func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
        if url.lastPathComponent == "config.json" {
            try Data("modified before unlink".utf8).write(to: destination)
        }
    }
}


extension MigrationCleanupTests {
    fileprivate func resumeCleanup(_ scenario: StorageBoundary) throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let source = files.parent.appendingPathComponent("app")
        let disk = source.appendingPathComponent("rootfs.ext4")
        let original = try Data(contentsOf: disk)
        let pause = try Migration(home: home, project: "demo", transfers: PauseCleanup(before: "config.json"))
        try #require(throws: PauseCleanup.Paused.self) { try pause.run() }
        let migrated = try #require(try files.load())
        let copy = try files.directory.appendingPathComponent("rootfs.ext4")
        let migration = try Migration(home: home, project: "demo")
        let repair: () throws -> Void

        switch scenario {
        case .serviceBinding:
            try files.db.update { rows in
                let count = try rows.change(
                    "DELETE FROM service_bindings WHERE container_id=?",
                    [migrated.id.description]
                )
                try #require(count == 1)
            }
            repair = {
                try files.db.update { rows in
                    let project = try #require(try rows.get(files.projectKey))
                    try rows.assign(migrated.id, project: project.id, service: "app", reservation: nil)
                }
            }
        case .diskBinding:
            let key = try FileIdentity(copy, type: S_IFREG).storageKey
            func write(_ value: String) throws {
                try files.db.update { rows in
                    let count = try rows.change(
                        "UPDATE disks SET disk=? WHERE container_id=?",
                        [value, migrated.id.description]
                    )
                    try #require(count == 1)
                }
            }
            try write("unverified")
            repair = { try write(key) }
        case .changedCopy:
            let log = try files.directory.appendingPathComponent("stdout.log")
            let backup = home.appendingPathComponent("saved.log")
            try manager.moveItem(at: log, to: backup)
            try manager.copyItem(at: backup, to: log)
            repair = {
                try manager.removeItem(at: log)
                try manager.moveItem(at: backup, to: log)
            }
        case .newSource:
            let other = files.parent.appendingPathComponent("new")
            try manager.createDirectory(at: other, withIntermediateDirectories: false)
            let extra = other.appendingPathComponent("rootfs.ext4")
            try original.write(to: extra)
            repair = {
                try #require(try Data(contentsOf: extra) == original)
                try manager.removeItem(at: other)
            }
        case .sourceLock:
            let lock = try FileHandle(forReadingFrom: disk)
            try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            repair = { try lock.close() }
        case .changeDuringCleanup:
            let interrupted = try Migration(
                home: home,
                project: "demo",
                transfers: ChangeDuringCleanup(destination: copy)
            )
            try #require(throws: Problem.self) { try interrupted.run(automatic: true) }
            try #require(!manager.fileExists(atPath: source.appendingPathComponent("config.json").path))
            repair = { try original.write(to: copy) }
        default: throw Problem("Unexpected migration fault")
        }

        if scenario != .changeDuringCleanup {
            // Invalid evidence and unavailable locks are not dispatch attempts.
            for _ in 0..<4 {
                try #require(throws: Problem.self) { try migration.run(automatic: true) }
                try #require(manager.fileExists(atPath: source.appendingPathComponent("config.json").path))
            }
        }
        try #require(try Data(contentsOf: disk) == original)
        try #require(try files.db.read { try $0.keys("migration") } == ["demo"])
        try repair()
        try migration.run(automatic: true)
        try migration.run(automatic: true)
        try #require(try files.load() == migrated)
        try #require(try Data(contentsOf: copy) == original)
        try #require(!manager.fileExists(atPath: source.path))
        try #require(try files.db.read { try $0.keys("migration").isEmpty })
    }
}


extension RetirementJournalTests {
    fileprivate func repeatMovedRetirement() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let original = try await moveDisk(files, using: FakeRuntime())
        let journal = RetirementJournal(home: home)
        try #require(original.movePending == true)
        try journal.purge(original, automatic: true)
        try journal.purge(original, automatic: true)
        try #require(try journal.observe(original) == .complete)
        try #require(try journal.pending().isEmpty)
    }

}
