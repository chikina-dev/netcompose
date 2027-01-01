import Darwin
import Domain
import Foundation
import LocalAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

struct PauseCleanup: MigrationTransfers {
    struct Paused: Error {}
    let before: String

    func removeItem(at url: URL) throws {
        if url.lastPathComponent == before { throw Paused() }
        try FileManager.default.removeItem(at: url)
    }
}


struct MigrationCleanupTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let manager = FileManager.default

    func prepare() throws -> ContainerFiles {
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let source = files.parent.appendingPathComponent("app")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        let boot = BootConfig(spec: Spec(image: "app", command: ["run"]), digest: "sha", arguments: ["run"])
        let legacy: [String: Any] = [
            "version": 1, "project": "demo", "service": "app", "manuallyStopped": true,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
        ]
        try JSONSerialization.data(withJSONObject: legacy).write(
            to: source.appendingPathComponent("config.json")
        )
        for name in ["rootfs.ext4", "stderr.log", "stdout.log"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        return files
    }


    @Test(arguments: [false, true])
    func shutdownIncludesUnpublishedMigration(replaced: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/continuity/legacyHandoff/\(replaced)"])
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        let pending = try #require(try journal.current())
        let identity = try #require(pending.target.identities?["demo"])
        try #require(pending.projects == ["demo"])
        try #require(try files.projectIdentity() == nil)

        if replaced {
            let disk = files.parent.appendingPathComponent("app/rootfs.ext4")
            let original = home.appendingPathComponent("original")
            try manager.moveItem(at: disk, to: original)
            try manager.copyItem(at: original, to: disk)
            let refused = try #require(try StartupCleanup.run(in: home)["demo"])
            try #require(throws: Problem.self) { _ = try refused.get() }
            try #require(try files.projectIdentity() == nil)
            try #require(try journal.current() == pending)
            try #require(manager.fileExists(atPath: disk.path))
            try manager.moveItem(at: disk, to: home.appendingPathComponent("replacement"))
            try manager.moveItem(at: original, to: disk)
        }

        let fixture = RecoveryContractTests()
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: try await fixture.makeCatalog(in: home),
            clock: clock
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(try files.projectIdentity() == identity)
        try #require(try journal.current() == pending)
        try #require(await runtime.launchRequests == 0)

        let other = Request(project: "other", service: "app", command: .lifecycle(.up, fixture.offline))
        let started = await daemon.handle(other)
        try #require(started.code == 0, "\(started.stderr)")
        try #require(try journal.current() == pending)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 0, "\(stop.stderr)")
        for _ in 0..<3 {
            for scan in [InventoryScan.durable, .memory] {
                for key in await daemon.discoverWork(scan) { _ = await daemon.review(key) }
            }
            try await daemon.waitForHostIdle()
        }
        try #require(try journal.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func interruptedCopyRequiresTheOriginalProject() throws {
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let project = files.parent.deletingLastPathComponent()
        let relocated = home.appendingPathComponent("relocated")
        let cut = try #require(StorageScenario.required.first { $0.first.point == .project }?.first)
        let fault = try WriteInterruption(in: home, cut: cut)
        do {
            try Migration(home: home, project: "demo").run()
            Issue.record("Unexpected publication")
        } catch {
            try #require(fault.observed(String(describing: error)))
        }
        try fault.remove()
        try manager.moveItem(at: project, to: relocated)

        let result = try #require(try StartupCleanup.run(in: home)["demo"])
        try #require(throws: Problem.self) { try result.get() }
        try #require(try ContainerFiles.projects(in: home).isEmpty)
        try manager.moveItem(at: relocated, to: project)
        let resumed = try #require(try StartupCleanup.run(in: home)["demo"]?.get())
        #expect(resumed.map(\.service) == ["app"])
    }

    @Test func staleDeletionReceiptCannotDiscardNewerConfiguration() throws {
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let directory = files.parent.appendingPathComponent("app")
        let storage = try StorageIdentity(in: directory)
        let config = directory.appendingPathComponent("config.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: config))
        var record = try #require(json as? [String: Any])
        record["manuallyStopped"] = false
        let receipt: [String: Any] = [
            "record": record, "device": storage.directory.device, "inode": storage.directory.inode,
            "disk": try JSONSerialization.jsonObject(with: JSONEncoder().encode(storage.disk)),
        ]
        let path = files.parent.appendingPathComponent(".deleting.app")
        try JSONSerialization.data(withJSONObject: receipt).write(to: path)
        let migration = try Migration(home: home, project: "demo")
        try #require(throws: Problem.self) { try migration.run() }
        #expect(try StorageIdentity(in: directory) == storage)
        #expect(try ContainerFiles.projects(in: home).isEmpty)
        #expect(manager.fileExists(atPath: path.path))

        try JSONSerialization.data(withJSONObject: record).write(to: config)
        try migration.run()
        #expect(try files.load() == nil)
        #expect(!manager.fileExists(atPath: path.path))
        #expect(!manager.fileExists(atPath: directory.path))
    }

    @Test func interruptedCreationAlongsideCommittedMember() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/migration/mixed -> recover committed members and discard unfinished disk"
        ])
        defer { try? manager.removeItem(at: home) }
        let app = try prepare()
        let staged = try ContainerFiles(home: home, project: "demo", service: "staged")
        let old = staged.parent.appendingPathComponent("staged")
        try manager.copyItem(at: app.parent.appendingPathComponent("app"), to: old)
        let config = old.appendingPathComponent("config.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: config))
        var pending = try #require(json as? [String: Any])
        pending["version"] = 2
        pending["service"] = "staged"
        pending["pendingCreation"] = true
        try JSONSerialization.data(withJSONObject: pending).write(to: config)

        let runtime = FakeRuntime()
        let files = try #require(try StartupCleanup.run(in: home)["demo"]?.get())
        let workspace = Workspace(project: "demo", home: home, runtime: runtime, launches: LaunchScope())
        let plan = try await workspace.planRestoration(files)
        try #require(Set(plan.definition.services.keys) == ["app"])
        _ = try await ResourceInventory.reconcile([plan], networks: runtime.networks, mode: .startup)
        let member = try await workspace.existing("staged")
        try await #require(throws: Problem.self) { try await member.apply(.start) }
        try #require(await runtime.launchRequests == 0)
        try await member.apply(.down)
        try #require(try staged.load() == nil)
        try #require(try app.load()?.manuallyStopped == true)
        try trial.finish(.passed)
    }


    @Test(arguments: MigrationBoundary.allCases)
    func cleanupRechecksEntireTransfer(_ fault: MigrationBoundary) throws {
        let trial = try Evidence.Trial([fault.rule])
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let source = files.parent.appendingPathComponent("app")
        let pause =
            switch fault {
            case .missingOriginalConfig: "rootfs.ext4"
            case .missingOriginalDisk: "stderr.log"
            case .missingOriginalLog: "stdout.log"
            default: "config.json"
            }
        let initial = try Migration(home: home, project: "demo", transfers: PauseCleanup(before: pause))
        try #require(throws: PauseCleanup.Paused.self) { try initial.run() }
        let migration = try Migration(home: home, project: "demo")
        let current = try #require(try files.load())
        let target = try files.directory

        func refused() throws {
            let remaining = try manager.contentsOfDirectory(atPath: source.path).sorted()
            try #require(throws: Problem.self) { try migration.run(automatic: true) }
            try #require(try manager.contentsOfDirectory(atPath: source.path).sorted() == remaining)
            try #require(try files.db.read { try $0.keys("migration") } == ["demo"])
        }

        switch fault {
        case .replacedDirectory:
            let saved = home.appendingPathComponent("saved")
            try manager.moveItem(at: source, to: saved)
            try manager.createDirectory(at: source, withIntermediateDirectories: false)
            try refused()
            try manager.removeItem(at: source)
            try manager.moveItem(at: saved, to: source)

        case .changedInventory:
            let metadata = try #require(try files.db.read { try $0.get(files.projectKey) })
            var replacement = metadata
            replacement.inventory?.containers["app"] = ContainerID()
            try files.db.update { try $0.put(files.projectKey, replacement) }
            try refused()
            try files.db.update { try $0.put(files.projectKey, metadata) }

        case .sourceBusy, .targetBusy:
            let disk = (fault == .sourceBusy ? source : target).appendingPathComponent("rootfs.ext4")
            let handle = try FileHandle(forReadingFrom: disk)
            try #require(flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            try refused()
            try handle.close()

        case .missingOriginalConfig, .missingOriginalDisk, .missingOriginalLog:
            let leaf =
                fault == .missingOriginalConfig
                ? "config.json" : (fault == .missingOriginalDisk ? "rootfs.ext4" : "stderr.log")
            try #require(!manager.fileExists(atPath: source.appendingPathComponent(leaf).path))
            let copy = target.appendingPathComponent(leaf)
            let bytes = try Data(contentsOf: copy)
            if fault == .missingOriginalConfig {
                let config = try JSONDecoder().decode(Configuration.self, from: bytes)
                let changed = Configuration(
                    project: config.project,
                    projectID: config.projectID,
                    service: config.service,
                    id: config.id,
                    boot: BootConfig(spec: config.boot.spec, digest: "bad", arguments: ["run"])
                )
                try JSONEncoder().encode(changed).write(to: copy)
            } else {
                try Data(repeating: 0, count: bytes.count).write(to: copy)
            }
            try refused()
            try bytes.write(to: copy)
        }

        try migration.run(automatic: true)
        try migration.run(automatic: true)
        try #require(try files.load() == current)
        try #require(!manager.fileExists(atPath: source.path))
        try #require(try files.db.read { try $0.keys("migration").isEmpty })
        try trial.finish(.passed)
    }
}


private struct ShortMigration: MigrationTransfers {
    let leaf: String

    func copyItem(at source: URL, to target: URL) throws {
        if source.lastPathComponent != leaf {
            return try FileManager.default.copyItem(at: source, to: target)
        }
        try Data(contentsOf: source).prefix(1).write(to: target)
        throw PauseCleanup.Paused()
    }

    func removeItem(at url: URL) throws { throw Problem("Unexpected source cleanup") }
}

extension MigrationCleanupTests {
    @Test(arguments: ["rootfs.ext4", "stdout.log", "stderr.log"])
    func shortCopyKeepsTheOriginalMigration(_ leaf: String) throws {
        defer { try? manager.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/constructed/migration/partial/\(leaf)"])
        let files = try prepare()
        let migration = try Migration(home: home, project: "demo", transfers: ShortMigration(leaf: leaf))
        try #require(throws: PauseCleanup.Paused.self) { try migration.run() }
        let folder = try #require(try manager.contentsOfDirectory(atPath: files.root.path).first)
        let partial = files.root.appendingPathComponent(folder).appendingPathComponent(leaf)
        let identity = try FileIdentity(partial, type: S_IFREG)
        let prior = try Data(contentsOf: partial)
        try #require(prior.count == 1)
        try #require(throws: Problem.self) { _ = try files.load() }
        try #require(try files.projectIdentity() == nil)

        try Migration(home: home, project: "demo").run(automatic: true)
        let record = try #require(try files.load())
        try #require(try FileIdentity(partial, type: S_IFREG) == identity)
        try #require(try Data(contentsOf: partial) == prior)
        let target = files.root.appendingPathComponent(record.id.description).appendingPathComponent(leaf)
        try #require(try Data(contentsOf: target) == Data(leaf.utf8))
        try #require(!manager.fileExists(atPath: files.parent.appendingPathComponent("app").path))
        try Migration(home: home, project: "demo").run()
        try #require(try files.load()?.id == record.id)
        try trial.finish(.passed)
    }

    @Test func busySourcePrecedesTheCheckpoint() async throws {
        defer { try? manager.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/inventory/busySource"])
        let files = try prepare()
        let path = files.parent.appendingPathComponent("app/rootfs.ext4")
        let lock = try FileIdentity(path, type: S_IFREG).lockDisk(at: path)
        let storage = ServiceHome(home)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        let listener = try Listener(home: home)
        let fixture = RecoveryContractTests()
        let catalog = try await fixture.makeCatalog(in: home)
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let status = await daemon.handle(fixture.request(.health))
        try #require(status.stdout.contains("pending operations 1, isolated projects 1"))
        try #require(try storage.hasPendingWork())
        try await ShutdownSequence(home: home, listener: listener).finish(
            guests: { try await daemon.shutdown() },
            network: {},
            stopNetwork: {}
        )
        try #require(
            try String(contentsOf: home.appendingPathComponent("daemon.lock"), encoding: .utf8) == "pending"
        )

        try lock.close()
        try Migration(home: home, project: "demo").run()
        try #require(try files.load() != nil)
        try #require(try !storage.hasPendingWork())
        try trial.finish(.passed)
    }
}

private struct InterruptedConfig: MigrationTransfers {
    let count: Int

    func moveItem(at source: URL, to target: URL) throws {
        let file = source.appendingPathComponent("config.json")
        let bytes = try Data(contentsOf: file)
        try bytes.prefix(count).write(to: file)
        throw PauseCleanup.Paused()
    }

    func removeItem(at url: URL) throws { throw Problem("Premature source cleanup") }
}

extension MigrationCleanupTests {
    @Test(arguments: [0, 32])
    func truncatedConfigKeepsItsStageAndResumes(_ count: Int) throws {
        let trial = try Evidence.Trial(["boundary/constructed/storage/configPrefix/\(count)"])
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let original = files.parent.appendingPathComponent("app/config.json")
        let bytes = try Data(contentsOf: original)
        let cut = try Migration(home: home, project: "demo", transfers: InterruptedConfig(count: count))
        try #require(throws: PauseCleanup.Paused.self) { try cut.run() }
        let directory = try #require(try manager.contentsOfDirectory(atPath: files.root.path).first)
        let partial = files.root.appendingPathComponent(directory).appendingPathComponent("config.json")
        let prior = try FileIdentity(partial, type: S_IFREG)
        try #require(try Data(contentsOf: original) == bytes)
        let savedID = try files.db.read { try $0.keys("migration-staging") }
        try #require(savedID.count == 1)
        try Migration(home: home, project: "demo").run(automatic: true)
        let record = try #require(try files.load())
        try #require([record.id.description] == savedID)
        try #require(try FileIdentity(partial, type: S_IFREG) == prior)
        try #require(try Data(contentsOf: partial).count == count)
        try #require(record.manuallyStopped && record.boot.arguments == ["run"])
        try #require(!manager.fileExists(atPath: original.path))
        try trial.finish(.passed)
    }
}

extension MigrationCleanupTests {
    @Test(arguments: [false, true])
    func retryRecognizesOnlyTheMovedCopy(foreign: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/movedCopy/foreign=\(foreign)"])
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let original = files.parent.appendingPathComponent("app/rootfs.ext4")
        let migration = try Migration(home: home, project: "demo")
        let cut = try #require(
            StorageScenario.required.first {
                $0.first.point == .project && $0.first.timing == .before
            }?.first
        )
        for _ in 0..<(foreign ? 1 : 3) {
            let interruption = try WriteInterruption(in: home, cut: cut)
            let error = try #require(throws: (any Error).self) { try migration.run(automatic: true) }
            try #require(interruption.observed(String(describing: error)))
            try interruption.remove()
        }
        let recorded = try files.db.read { try $0.keys("migration-staging") }
        try #require(recorded.count == 1)
        let target = files.root.appendingPathComponent(recorded[0])
        let physical = try StorageIdentity(in: target)
        if foreign {
            let id = ContainerID()
            let other = files.root.appendingPathComponent(id.description)
            try manager.copyItem(at: target, to: other)
            let file = other.appendingPathComponent("config.json")
            let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: file))
            let replacement = Configuration(
                project: "demo",
                projectID: ProjectID(),
                service: "app",
                id: id,
                boot: config.boot
            )
            try JSONEncoder().encode(replacement).write(to: file)
            try #require(throws: Problem.self) { try migration.run(automatic: true) }
            try #require(try files.projectIdentity() == nil)
            try #require(try Data(contentsOf: original) == Data("rootfs.ext4".utf8))
            try #require(
                try Data(contentsOf: other.appendingPathComponent("rootfs.ext4")) == Data("rootfs.ext4".utf8)
            )
            try manager.moveItem(at: other, to: home.appendingPathComponent("outside"))
            try migration.run(automatic: true)
        } else {
            let fixture = RecoveryContractTests()
            let runtime = FakeRuntime()
            let daemon = Daemon(
                home: home,
                runtime: runtime,
                catalog: try await fixture.makeCatalog(in: home),
                clock: ManualClock(deliverAlarms: false)
            )
            try await daemon.restore(StartupCleanup.run(in: home))
            try #require(try files.projectIdentity() == nil)
            try #require(await runtime.launchRequests == 0)
            let initial = await daemon.handle(fixture.request(.project(.start, nil, ["app"])))
            try #require(initial.code == 1 && initial.stderr.contains("Imported demo"), "\(initial.stderr)")
            try #require(try files.load()?.id.description == recorded[0])
            try #require(await runtime.launchRequests == 0)
            let result = await daemon.handle(fixture.request(.project(.start, nil, ["app"])))
            try #require(result.code == 0, "\(result.stderr)")
            try #require(await runtime.launchRequests == 1)
            try await daemon.shutdown()
        }
        let record = try #require(try files.load())
        try #require(record.id.description == recorded[0])
        try #require(try StorageIdentity(in: files.directory) == physical)
        try #require(!manager.fileExists(atPath: original.path))
        try trial.finish(.passed)
    }
}

extension MigrationCleanupTests {
    @Test func acceptedStopSurvivesInterruptedSourceCleanup() async throws {
        let trial = try Evidence.Trial(["boundary/executed/storage/stopDuringCleanup"])
        defer { try? manager.removeItem(at: home) }
        let files = try prepare()
        let old = files.parent.appendingPathComponent("app")
        let source = old.appendingPathComponent("rootfs.ext4")
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old.path)
        let fixture = RecoveryContractTests()
        let runtime = FakeRuntime()
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: try await fixture.makeCatalog(in: home),
            clock: ManualClock(deliverAlarms: false)
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        let id = try #require(try files.load()?.id)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 0, "\(stop.stderr)")
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try Data(contentsOf: source) == Data("rootfs.ext4".utf8))
        try #require(await runtime.launchRequests == 0)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path)
        let start = await daemon.handle(fixture.request(.project(.start, nil, ["app"])))
        try #require(start.code == 0, "\(start.stderr)")
        try #require(try files.load()?.id == id)
        try #require(await runtime.launchRequests == 1)
        try #require(!manager.fileExists(atPath: source.path))
        try #require(try files.db.read { try $0.keys("migration").isEmpty })
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
