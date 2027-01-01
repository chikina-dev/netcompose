import ContainerizationArchive
import Darwin
import Domain
import Foundation
import Testing

import struct ContainerizationOCI.MediaTypes

@testable import Images
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct InterruptedUnpacker: DiskUnpacker {
    func unpack(_ config: BootConfig, to output: DiskDestination) throws -> FileHandle {
        let disk = output.path
        // Another writer won the race for this name. The unpacker never
        // created its output and therefore cannot attest to the file.
        try Data("unrelated".utf8).write(to: disk, options: .withoutOverwriting)
        throw Problem("Unpack interrupted")
    }
}

private struct SurveyingUnpacker: DiskUnpacker {
    let home: URL
    let daemon: Daemon

    func unpack(_ config: BootConfig, to output: DiskDestination) async throws -> FileHandle {
        try await output.create { file in
            try file.write(contentsOf: Data("partial".utf8))
            _ = await daemon.discoverWork(.durable)
            try #require(try ContainerFiles.unindexedStorage(in: home).isEmpty)
            try #require(await daemon.isolated.isEmpty)
            try #require(try ContainerFiles.existing(in: home).isEmpty)
        }
    }
}


private struct ObservedUnpacker: DiskUnpacker {
    let movedTo: URL?
    var interrupted = true

    func unpack(_ config: BootConfig, to output: DiskDestination) async throws -> FileHandle {
        let disk = output.path
        return try await output.create { file in
            try file.write(contentsOf: Data("owned".utf8))
            if let movedTo {
                try FileManager.default.moveItem(at: disk, to: movedTo)
                try Data("unrelated".utf8).write(to: disk, options: .withoutOverwriting)
            }
            if interrupted { throw Problem("Confirmation interrupted") }
        }
    }
}


private struct ReplacingMigrationTarget: MigrationTransfers {
    func moveItem(at source: URL, to target: URL) throws {
        try FileManager.default.moveItem(at: source, to: target)
        let original = target.appendingPathExtension("original")
        try FileManager.default.moveItem(at: target, to: original)
        try FileManager.default.copyItem(at: original, to: target)
    }

    func removeItem(at url: URL) throws {
        Issue.record("A replacement directory authorized removal of \(url.lastPathComponent)")
    }
}


struct DiskOwnershipTests {
    private let fixture = RecoveryContractTests()
    private var home: URL { fixture.home }
    private var files: ContainerFiles {
        get throws { try ContainerFiles(home: home, project: "demo", service: "app") }
    }

    @Test func supportedRootFilesystemLayers() throws {
        let trial = try Evidence.Trial(["boundary/constructed/continuity/rootfsLayers"])
        let formats: [(ContainerizationArchive.Filter, [String])] = [
            (.none, [MediaTypes.imageLayer, MediaTypes.dockerImageLayer]),
            (.gzip, [MediaTypes.imageLayerGzip, MediaTypes.dockerImageLayerGzip]),
            (.zstd, [MediaTypes.imageLayerZstd, MediaTypes.dockerImageLayerZstd]),
        ]
        for (filter, types) in formats {
            for media in types {
                try #require(try ImageCatalog.compression(for: media) == filter)
            }
        }
        try #require(throws: Problem.self) { try ImageCatalog.compression(for: "unknown") }
        try trial.finish(.passed)
    }

    @Test func diskReceiptsNeverStoreConfigurationContents() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let marker = "private-\(UUID())"
        let boot = await runtime.resolve(
            Spec(image: "app", command: ["run"], environment: ["FIRST": "a", "SECRET": marker, "Z": "b"])
        )
        let transaction = try files.reserveFixtureDisk()
        var creation = try DiskPreparation(files, boot: boot, transaction: transaction)
        func verifyMetadata() throws {
            let database = try Data(contentsOf: home.appendingPathComponent("metadata.db"))
            #expect(database.range(of: Data(marker.utf8)) == nil)
        }
        while try await creation.advance(using: runtime) { try verifyMetadata() }
        let record = try creation.finish()
        try files.simulateCompletion(transaction)
        let intent = try #require(try files.db.read { try $0.get(files.index) })
        #expect(intent.configurationDigest?.count == 32)
        #expect(record.boot == boot)
        var removal = try RetirementOperation(files, intent: intent, expected: record)
        while try removal.advance() { try verifyMetadata() }
        let retired = try #require(removal.retired)
        #expect(retired.configurationDigest == intent.configurationDigest)
        try RetirementJournal(home: home).purge(retired, automatic: false)
        try verifyMetadata()
    }

    @Test(arguments: [false, true])
    func aLostReservationStopsTheNextFileOperation(stageCreated: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(fixture.offline)
        let tx = try files.reserveFixtureDisk()
        var creation = try DiskPreparation(files, boot: boot, transaction: tx)
        if stageCreated { _ = try await creation.advance(using: runtime) }
        try files.simulateCompletion(tx)
        await #expect(throws: Problem.self) { _ = try await creation.advance(using: runtime) }
        let stage = files.root.appendingPathComponent(".creating-\(creation.id)")
        #expect(try ContainerFiles.isDirectory(stage) == stageCreated)
        #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("rootfs.ext4").path))
    }

    @Test func activeUnpackHasAnOwnerBeforeContentsAreReady() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/writingDisk"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let boot = await runtime.resolve(fixture.offline)
        let prepared = try await files.prepareDisk(boot, using: SurveyingUnpacker(home: home, daemon: daemon))
        let record = prepared.take()
        try #require(record.boot == boot)
        try #require(await daemon.isolated.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func aFailedWriterCannotAdoptAnUnrelatedOutput() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(fixture.offline)
        let transaction = try files.reserveFixtureDisk()
        let id = try #require(try files.pendingOperation()?.creating?[files.service])
        let path = files.root.appendingPathComponent(".creating-\(id)/rootfs.ext4")
        await #expect(throws: Problem.self) {
            try await files.materialize(boot, transaction: transaction, using: InterruptedUnpacker())
        }
        try files.discardStage(id, transaction: transaction)
        try files.simulateCompletion(transaction)
        try StartupCleanup.run(in: home)
        #expect(try Data(contentsOf: path) == Data("unrelated".utf8))
        #expect(try ContainerFiles.unindexedStorage(in: home)["@disk/\(id)"] != nil)
    }

    @Test(arguments: [false, true])
    func failedConfirmationCanOnlyDiscardTheWritersOwnOutput(replaced: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let boot = await FakeRuntime().resolve(fixture.offline)
        let transaction = try files.reserveFixtureDisk()
        let id = try #require(try files.pendingOperation()?.creating?[files.service])
        let original = home.appendingPathComponent("original")
        let unpacker = ObservedUnpacker(movedTo: replaced ? original : nil)
        await #expect(throws: Problem.self) {
            try await files.materialize(boot, transaction: transaction, using: unpacker)
        }
        let stage = files.root.appendingPathComponent(".creating-\(id)")
        let receipt = try RetirementJournal(home: home).staging()[id]
        if replaced {
            #expect(receipt == transaction)
            #expect(try Data(contentsOf: original) == Data("owned".utf8))
            #expect(
                try Data(contentsOf: stage.appendingPathComponent("rootfs.ext4")) == Data("unrelated".utf8)
            )
        } else {
            #expect(receipt == nil)
            #expect(try !ContainerFiles.isDirectory(stage))
        }
    }

    @Test(arguments: [false, true])
    func successfulUnpackCarriesTheOriginalFile(replaced: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/unpack/\(replaced)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let boot = await FakeRuntime().resolve(fixture.offline)
        let transaction = try files.reserveFixtureDisk()
        let id = try #require(try files.pendingOperation()?.creating?[files.service])
        let original = home.appendingPathComponent("original")
        let unpacker = ObservedUnpacker(movedTo: replaced ? original : nil, interrupted: false)
        if replaced {
            try await #require(throws: Problem.self) {
                try await files.materialize(boot, transaction: transaction, using: unpacker)
            }
            try #require(try files.db.read { try $0.get(files.index) } == nil)
            let path = files.root.appendingPathComponent(".creating-\(id)/rootfs.ext4")
            try #require(try Data(contentsOf: path) == Data("unrelated".utf8))
            try #require(try Data(contentsOf: original) == Data("owned".utf8))
        } else {
            let prepared = try await files.prepareDisk(boot, transaction: transaction, using: unpacker)
            let record = prepared.take()
            try #require(record.id == id)
            try #require(try files.load()?.id == id)
        }
        try trial.finish(.passed)
    }

    @Test func durableScanRechecksReservationAndTransactionBeforeDiscarding() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let files = try files
        let transaction = try files.reserveFixtureDisk()
        let boot = await runtime.resolve(fixture.offline)
        try await files.materialize(boot, transaction: transaction, using: runtime)
        let id = try #require(try files.pendingOperation()?.creating?[files.service])
        let stage = files.root.appendingPathComponent(".creating-\(id)")
        let original = try StorageIdentity(in: stage)
        let target = ReconciliationTarget.staging(id, transaction)
        #expect(await daemon.discoverWork(.durable).contains(target))
        _ = await daemon.review(target)
        #expect(try StorageIdentity(in: stage) == original)
        try files.simulateCompletion(transaction)
        _ = await daemon.review(.staging(id, TransactionID()))
        #expect(try StorageIdentity(in: stage) == original)
        #expect(try ServiceHome(home).hasPendingWork())
        let trial = try Evidence.Trial(["boundary/executed/convergence/stagedCount"])
        let report = await daemon.handle(fixture.request(.health)).stdout
        try #require(report.contains("Staged disk pending: \(id) (\(transaction))"))
        try #require(!report.contains("pending operations 0,"))
        try trial.finish(.passed)

        let trash = files.root.appendingPathComponent(".deleting-\(id)")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        _ = await daemon.review(target)
        #expect(try StorageIdentity(in: stage) == original)
        #expect(try ContainerFiles.unindexedStorage(in: home)["@disk/\(id)"] != nil)
        try FileManager.default.removeItem(at: trash)
        #expect(await daemon.discoverWork(.durable).contains(target))
        _ = await daemon.review(target)
        #expect(try !ContainerFiles.isDirectory(stage))
        #expect(await !daemon.discoverWork(.durable).contains(target))
        try await daemon.shutdown()
    }

    @Test func registeredCreationCannotPublishAChangedBootConfiguration() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(fixture.offline)
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        while creation.phase != .registered { _ = try await creation.advance(using: runtime) }
        let config = files.root.appendingPathComponent(".creating-\(creation.id)/config.json")
        let original = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: config))
        let changed = Configuration(
            project: original.project,
            projectID: original.projectID,
            service: original.service,
            id: original.id,
            boot: BootConfig(spec: boot.spec, digest: "changed", arguments: [])
        )
        try JSONEncoder().encode(changed).write(to: config)
        #expect(throws: Problem.self) { try ContainerFiles.resumeCreations(in: home, project: files.project) }
        #expect(try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: config)) == changed)
        #expect(try !ContainerFiles.isDirectory(files.root.appendingPathComponent(creation.id.description)))
    }

    @Test func retirementWaitsForAnOpenFileDescriptionWriter() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        let directory = try files.directory
        let original = try StorageIdentity(in: directory)
        let writer = try FileHandle(forUpdating: directory.appendingPathComponent("rootfs.ext4"))
        defer { try? writer.close() }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        let status = fcntl(writer.fileDescriptor, F_OFD_SETLK, &lock)
        try #require(status == 0)
        _ = try? await project.run(.down, selected: [])
        let journal = RetirementJournal(home: home)
        let item = try #require(try journal.pending().first)
        #expect(try StorageIdentity(in: directory) == original)
        #expect(throws: PendingDiskRemoval.self) { try journal.purge(item, automatic: false) }
        #expect(try StorageIdentity(in: directory) == original)
        try writer.close()
        try journal.purge(item, automatic: false)
        #expect(try journal.pending().isEmpty)
        #expect(try !ContainerFiles.isDirectory(directory))
        try await daemon.shutdown()
    }

    @Test func aRegularLogAddedAfterRetirementIsPreserved() async throws {
        let suite = RetirementJournalTests()
        let home = suite.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await suite.retire(files, using: FakeRuntime())
        let journal = RetirementJournal(home: home)
        let trash = files.root.appendingPathComponent(".deleting-\(receipt.id)")
        let output = trash.appendingPathComponent("stdout.log")
        let unrelated = Data("another writer".utf8)
        try unrelated.write(to: output, options: .atomic)
        #expect(throws: PendingDiskRemoval.self) { try journal.purge(receipt, automatic: true) }
        #expect(try StorageIdentity(in: trash) == receipt.storage)
        #expect(try Data(contentsOf: output) == unrelated)
    }

    @Test func anUnavailableWriterDoesNotConsumePhysicalRetries() async throws {
        let suite = RetirementJournalTests()
        let home = suite.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await suite.retire(files, using: FakeRuntime())
        let trash = files.root.appendingPathComponent(".deleting-\(receipt.id)")
        let disk = trash.appendingPathComponent("rootfs.ext4")
        let writer = try FileHandle(forUpdating: disk)
        defer { try? writer.close() }
        let locked = flock(writer.fileDescriptor, LOCK_EX | LOCK_NB)
        try #require(locked == 0)
        let journal = RetirementJournal(home: home)
        let clock = ManualClock()
        for _ in 0..<4 {
            #expect(throws: PendingDiskRemoval.self) {
                try journal.purge(receipt, automatic: true, clock: clock)
            }
            #expect(try StorageIdentity(in: trash) == receipt.storage)
            #expect(try journal.pending().first?.attempts.started == 0)
            clock.advance(by: .seconds(1))
        }
        try writer.close()
        try journal.purge(receipt, automatic: true, clock: clock)
        #expect(try journal.pending().isEmpty)
    }

    @Test func migrationKeepsUnidentifiedLegacyScratchFiles() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try files.parent.appendingPathComponent(".creating-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appendingPathComponent("rootfs.ext4")
        try Data("unidentified".utf8).write(to: disk)
        try StartupCleanup.run(in: home)
        #expect(try Data(contentsOf: disk) == Data("unidentified".utf8))
        try #require(try ServiceHome(home).hasPendingWork())
        let preserved = home.appendingPathComponent("preserved")
        try FileManager.default.moveItem(at: folder, to: preserved)
        try StartupCleanup.run(in: home)
        try #require(try !ServiceHome(home).hasPendingWork())
        try #require(
            try Data(contentsOf: preserved.appendingPathComponent("rootfs.ext4")) == Data("unidentified".utf8)
        )
    }

    @Test func migrationCannotAdoptAnIdenticalReplacementDirectory() throws {
        let fixture = MigrationCleanupTests()
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try fixture.prepare()
        let source = files.parent.appendingPathComponent(files.service)
        let physical = try StorageIdentity(in: source)
        let migration = try Migration(
            home: home,
            project: files.project,
            transfers: ReplacingMigrationTarget()
        )
        #expect(throws: Problem.self) { try migration.run() }
        #expect(throws: Problem.self) { try Migration(home: home, project: files.project).run() }
        #expect(try StorageIdentity(in: source) == physical)
        #expect(try ContainerFiles.projects(in: home).isEmpty)
    }

    @Test func rollbackRechecksWritersStreamsAndCheckpointRevision() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files
        let runtime = FakeRuntime()
        let staged = try await files.prepare(runtime.resolve(fixture.offline), runtime: runtime)
        let saved = try files.activatedFixture(staged)
        try files.checkpointLogs(saved)
        let directory = try files.directory
        let output = directory.appendingPathComponent("stdout.log")
        let bytes = Data("unpublished".utf8)
        try bytes.write(to: output)
        let writer = try FileHandle(forUpdating: directory.appendingPathComponent("rootfs.ext4"))
        defer { try? writer.close() }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        let status = fcntl(writer.fileDescriptor, F_OFD_SETLK, &lock)
        try #require(status == 0)
        #expect(throws: Problem.self) { try files.resumeLogRollback() }
        #expect(try Data(contentsOf: output) == bytes)
        try writer.close()

        var prior = try #require(try LogRestoration(files, id: saved.id))
        try prior.advance()
        try prior.advance()
        try bytes.write(to: output)
        #expect(throws: Problem.self) { try prior.advance() }
        #expect(throws: Problem.self) { try files.openLogs() }
        try files.resumeLogRollback()
        try files.checkpointLogs(saved)
        #expect(throws: Problem.self) { try prior.advance() }
        #expect(try ContainerFiles.hasUnpublishedLogs(in: home))
        try files.resumeLogRollback()
        #expect(try !ContainerFiles.hasUnpublishedLogs(in: home))
        #expect(try Data(contentsOf: output).isEmpty)
    }
}
