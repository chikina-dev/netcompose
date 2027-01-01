import Domain
import Foundation
import LocalAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

extension OperationReader {
    /// Tests expecting a complete inventory must fail on damaged requests.
    func unfinishedRequests() throws -> Set<UUID> {
        let inventory = try operationInventory()
        if let issue = inventory.issues.values.first { throw issue }
        return inventory.ids
    }
}

struct PersistenceInventoryTests {
    let fixture = RecoveryContractTests()
    var home: URL { fixture.home }

    enum IndexedDamage: String, CaseIterable {
        case missingDisk, replacedDisk, missingConfiguration, missingDirectory
    }

    @Test(arguments: IndexedDamage.allCases)
    func registeredStorageIsCheckedAtShutdown(_ damage: IndexedDamage) async throws {
        let trial = try Evidence.Trial(["boundary/executed/persistence/indexedStorage/\(damage.rawValue)"])
        let root = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let listener = try Listener(home: root)
        let runtime = FakeRuntime()
        let daemon = Daemon(home: root, runtime: runtime, catalog: try await fixture.makeCatalog(in: root))
        try await daemon.restore(StartupCleanup.run(in: root))
        try #require(
            await daemon.handle(fixture.request(.project(.up, ["app": fixture.offline], []))).code == 0
        )
        try #require(await daemon.handle(fixture.request(.project(.stop, nil, []))).code == 0)

        let files = try ContainerFiles(home: root, project: "demo", service: "app")
        let original = try #require(try files.load())
        let directory = try files.directory
        let path: URL =
            switch damage {
            case .missingDisk, .replacedDisk: directory.appendingPathComponent("rootfs.ext4")
            case .missingConfiguration: directory.appendingPathComponent("config.json")
            case .missingDirectory: directory
            }
        let home = ServiceHome(root)
        try #require(try !home.hasPendingWork())
        let reserved = root.appendingPathComponent("original")
        try manager.moveItem(at: path, to: reserved)
        if damage == .replacedDisk { try manager.copyItem(at: reserved, to: path) }

        let status = await daemon.handle(fixture.request(.health))
        try #require(status.stdout.contains("demo: Quarantined"), "\(status.stdout)")
        try #require(try home.hasPendingWork())
        let sequence = ShutdownSequence(home: root, listener: listener)
        try await sequence.finish(guests: { try await daemon.shutdown() }, network: {}, stopNetwork: {})
        let receipt = root.appendingPathComponent("daemon.lock")
        try #require(try String(contentsOf: receipt, encoding: .utf8) == "pending")
        try #require(try home.hasPendingWork())

        if damage == .replacedDisk { try manager.moveItem(at: path, to: root.appendingPathComponent("copy")) }
        try manager.moveItem(at: reserved, to: path)
        try #require(try !home.hasPendingWork())
        try #require(try files.load() == original)
        try #require(await runtime.launchRequests == 1)
        try trial.finish(.passed)
    }

    @Test func malformedDiskIdentityDoesNotAbortStartupForOtherProjects() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        for project in ["demo", "other"] {
            _ = try await daemon.workspace(project).run(.up, specs: ["app": fixture.offline], selected: [])
        }
        try await daemon.shutdown()
        let healthy = try ContainerFiles(home: home, project: "other", service: "app")
        let saved = try #require(try healthy.load())
        try healthy.db.update { rows in
            try rows.execute(
                """
                INSERT INTO containers(id,project_id,service)
                    SELECT 'invalid-id',id,'broken' FROM projects WHERE name='demo';
                INSERT INTO disks(container_id,directory,disk,manual_stop)
                    VALUES('invalid-id','bad-directory','bad-disk',0);
                """
            )
            try #require(try rows.select("PRAGMA foreign_key_check").isEmpty)
        }

        let issues = try ContainerFiles.unindexedStorage(in: home)
        #expect(issues["demo"]?.description.contains("invalid-id") == true)
        #expect(issues["other"] == nil)
        let startup = try StartupCleanup.run(in: home)
        guard case .failure = startup["demo"], case .success(let files) = startup["other"] else {
            throw Problem("Invalid disk did not remain isolated to its project")
        }
        #expect(try files.first?.load() == saved)
        #expect(
            try healthy.db.read { try $0.select("SELECT disk FROM disks WHERE container_id='invalid-id'") }
                == [["bad-disk"]]
        )
    }

    @Test(arguments: InventoryFault.allCases)
    func verifiesIndependentEvidence(_ fault: InventoryFault) async throws {
        let trial = try Evidence.Trial([fault.rule])
        defer { try? FileManager.default.removeItem(at: home) }

        switch fault {
        case .missingDetail, .malformedDetail, .wrongOperation, .wrongBinding, .trashOnly:
            try await RetirementJournalTests().verifyRetirementInventory(fault)
        case .wrongService, .wrongManualBit, .foreignGroup:
            try await verifyStopOwnership(fault)
        case .missingProject, .missingContainer:
            try await verifyMissingRecord(fault)
        case .committed, .rejected, .laterValue, .missingDatabase, .failedStatement:
            try verifyCommit(fault)
        }
        try trial.finish(.passed)
    }
}


extension PersistenceInventoryTests {
    private func verifyStopOwnership(_ fault: InventoryFault) async throws {
        let daemon = try await fixture.setup(FakeRuntime())
        let spec = fixture.offline
        let launch = fixture.request(.project(.up, ["app": spec, "worker": spec], []))
        try #require(await daemon.handle(launch).code == 0)
        _ = try await daemon.workspace("other").run(.up, specs: ["app": spec], selected: [])
        try await daemon.shutdown()

        let app = try ContainerFiles(home: home, project: "demo", service: "app")
        let worker = try ContainerFiles(home: home, project: "demo", service: "worker")
        let a = try #require(try app.load())
        let b = try #require(try worker.load())
        try app.recordStops([a, b])
        let member = try Controller(files: app, runtime: FakeRuntime())
        let completion = try #require(try await member.stopCompletion())
        let valid = try #require(try app.verifiedStops())
        try #require(valid.targets == ["app": a.id, "worker": b.id])

        try app.db.update { rows in
            switch fault {
            case .wrongService:
                // Preserve the entire ID set, changing only which service owns each ID.
                let original = try #require(try rows.data(app.stops))
                let swapped = String(decoding: original, as: UTF8.self)
                    .replacingOccurrences(of: a.id.rawValue.uuidString, with: "TEMP")
                    .replacingOccurrences(of: b.id.rawValue.uuidString, with: a.id.rawValue.uuidString)
                    .replacingOccurrences(of: "TEMP", with: b.id.rawValue.uuidString)
                try #require(Data(swapped.utf8) != original)
                try rows.write(app.stops, Data(swapped.utf8))
            case .wrongManualBit:
                var value = try #require(try rows.get(worker.index))
                value.manuallyStopped = false
                try rows.put(worker.index, value)
            case .foreignGroup:
                let updated = try rows.change(
                    "UPDATE records SET project_id=(SELECT id FROM projects WHERE name='other') WHERE namespace='stops' AND key='demo'",
                    []
                )
                try #require(updated == 1)
            default: throw Problem("Unexpected stop test")
            }
        }

        let damaged = try app.db.read { try $0.data(app.stops) }
        let saved = try #require(try app.db.read { try $0.get(app.index) })
        try #require(throws: Problem.self) { try app.verifiedStops() }
        try #require(throws: Problem.self) { try LocalStorage(home: home).admissionSnapshot(project: "demo") }
        try #require(throws: Problem.self) { try app.confirmStop(completion) }
        try #require(throws: Problem.self) { try app.recordStops([a]) }
        try #require(throws: Problem.self) {
            try app.db.update { try app.supersedeStops(["app": a.id], in: $0) }
        }
        try #require(try app.db.read { try $0.data(app.stops) } == damaged)
        try #require(try app.db.read { try $0.get(app.index) } == saved)
    }

    private func verifyMissingRecord(_ fault: InventoryFault) async throws {
        let daemon = try await fixture.setup(FakeRuntime())
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try #require(try files.load() == nil)
        try #require(try files.membership() == nil)
        let launch = fixture.request(.project(.up, ["app": fixture.offline], []))
        try #require(await daemon.handle(launch).code == 0)
        try await daemon.shutdown()
        let location = try files.directory
        let disk = try StorageIdentity(in: location)
        if fault == .missingProject {
            try files.db.update { try $0.put(files.projectKey, nil) }
            try #require(try ContainerFiles.projects(in: home).contains("demo"))
            try #require(throws: Problem.self) { try files.membership() }
        } else {
            try files.db.update { try $0.put(files.index, nil) }
        }
        try #require(throws: Problem.self) { try files.inspect() }
        try #require(try StorageIdentity(in: location) == disk)
    }
}


extension RetirementJournalTests {
    fileprivate func verifyRetirementInventory(_ fault: InventoryFault) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let journal = RetirementJournal(home: home)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let other = try ContainerFiles(home: home, project: "other", service: "app")
        let broken = try await retire(files, using: FakeRuntime())
        let valid = try await retire(other, using: FakeRuntime())
        // An extra payload referencing a receipt also prevents SQLite from
        // releasing that receipt. Keep the independent control disjoint.
        let linked =
            fault == .wrongBinding
            ? try await retire(
                ContainerFiles(home: home, project: "linked", service: "app"),
                using: FakeRuntime()
            )
            : nil
        let directory = files.root.appendingPathComponent(".deleting-\(broken.id)")
        let initial = try StorageIdentity(in: directory)

        try files.db.update { rows in
            switch fault {
            case .missingDetail, .trashOnly:
                try rows.put(broken.key, nil)
                if fault == .trashOnly {
                    try rows.change("DELETE FROM retirements WHERE id=?", [broken.id.description])
                }
            case .malformedDetail:
                try rows.write(broken.key, Data("{}".utf8))
            case .wrongOperation:
                try rows.change(
                    "UPDATE retirements SET operation_id=? WHERE id=?",
                    [TransactionID().description, broken.id.description]
                )
            case .wrongBinding:
                let changed = try rows.change(
                    "UPDATE records SET retirement_id=? WHERE namespace='retired-disks' AND key=?",
                    [try #require(linked).id.description, broken.id.description]
                )
                try #require(changed == 1)
            default: throw Problem("Unexpected retirement test")
            }
        }

        let inventory = try journal.inventory()
        try #require(inventory.damaged[broken.id.description] != nil)
        if let linked { try #require(inventory.damaged[linked.id.description] != nil) }
        try #require(!inventory.verified.contains { $0.id == broken.id })
        let store = LocalStorage(home: home)
        let executable = try store.retirements()
        try #require(executable.map(\.id) == [valid.id])
        try store.disks.reclaim(executable[0].key, under: .automatic)
        try #require(
            try !ContainerFiles.isDirectory(other.root.appendingPathComponent(".deleting-\(valid.id)"))
        )
        try #require(try ServiceHome(home).hasPendingWork())
        try #require(try store.unindexedStorage()["@disk/\(broken.id)"] != nil)
        try #require(try StorageIdentity(in: directory) == initial)
    }
}


extension PersistenceInventoryTests {
    private func verifyCommit(_ fault: InventoryFault) throws {
        let database = Database(home: home)
        let key = Key<Int>("test", "revision")
        try database.update { try $0.put(key, 1) }

        var writes = 0
        var reads = 0
        func commit() throws -> Int {
            try database.commit { rows in
                writes += 1
                try rows.replace(key, matching: 1, with: 2)

                // End the real SQLite transaction here. The outer COMMIT will
                // fail without telling its caller which state survived.
                switch fault {
                case .failedStatement: throw Problem("statement rejected")
                case .rejected: try rows.execute("ROLLBACK")
                case .committed, .laterValue, .missingDatabase:
                    try rows.execute("COMMIT")
                    if fault == .laterValue { try rows.put(key, 3) }
                    if fault == .missingDatabase {
                        try FileManager.default.moveItem(
                            at: home.appendingPathComponent("metadata.db"),
                            to: home.appendingPathComponent("saved.db")
                        )
                    }
                default: throw Problem("Unexpected commit test")
                }
                return 2
            } verify: { rows, next in
                reads += 1
                guard let value = try rows.get(key) else { return .unknown }
                return .compare(value, prior: 1, next: next)
            }
        }

        switch fault {
        case .committed:
            try #require(try commit() == 2)
        case .rejected, .failedStatement:
            try #require(throws: Problem.self) { try commit() }
        case .laterValue, .missingDatabase:
            try #require(throws: UnconfirmedWrite.self) { try commit() }
        default: throw Problem("Unexpected commit test")
        }
        try #require(writes == 1)
        try #require(reads == (fault == .failedStatement || fault == .missingDatabase ? 0 : 1))
        if fault == .missingDatabase {
            try #require(
                !FileManager.default.fileExists(atPath: home.appendingPathComponent("metadata.db").path)
            )
        } else {
            let value = try database.read { try $0.get(key) }
            try #require(value == (fault == .laterValue ? 3 : (fault == .committed ? 2 : 1)))
        }
    }
}
