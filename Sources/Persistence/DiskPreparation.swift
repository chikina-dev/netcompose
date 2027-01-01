import Domain
import Foundation
@_spi(Persistence) import Lifecycle

extension ContainerFiles {
    /// The disk can be unpacked while the network owner prepares a lease.
    /// Registration and publication still require the current candidate.
    func materialize(
        _ boot: BootConfig,
        transaction: TransactionID,
        using unpacker: any DiskUnpacker
    ) async throws {
        var disk = try DiskPreparation(self, boot: boot, transaction: transaction)
        do {
            while disk.phase != .configured {
                try Task.checkCancellation()
                guard try await disk.advance(using: unpacker) else { throw Problem("Incomplete disk") }
            }
        } catch {
            _ = try disk.resolveFailure()
            throw error
        }
    }

    func discardStage(_ expected: ContainerID?, transaction: TransactionID) throws {
        try checkWithdrawal(transaction, owner: Owner(project: project, service: service))
        let reservation = try db.read { rows -> ContainerID? in
            let key = try operationKey(transaction, in: rows)
            guard let operation = try rows.get(key), operation.change.id == transaction,
                !operation.committed, operation.change.project == project
            else { throw Problem("Staging transaction changed") }
            return operation.creating?[service]
        }
        guard expected == nil || expected == reservation else { throw Problem("Staging target changed") }
        guard let id = reservation else { return }
        try DiskExclusion.withLock(id) {
            let key = Key<StagedDisk>(StagedDisk.namespace, id.description)
            guard let saved = try db.read({ try $0.get(key) }) else { return }
            guard saved.id == id, saved.operation == transaction, try saved.hasNoOwner(in: db) else {
                throw Problem("Staging owner changed")
            }
            let paths = PreparationPaths(root: root, id: id)
            guard try paths.observation(indexed: false) != .conflict else {
                throw Problem("Conflicting staging directory")
            }
            if try ContainerFiles.isDirectory(paths.stage) {
                // A failed unpack cannot certify an output. Leave that path
                // and its directory witness for diagnosis after withdrawal.
                if saved.disk == nil, try !saved.matches(paths.stage) { return }
                try paths.discard(saved)
            }
            try saved.forget(in: db)
        }
    }

    func stage(
        _ boot: BootConfig,
        transaction: TransactionID,
        using unpacker: any DiskUnpacker
    ) async throws -> Record {
        var creation = try DiskPreparation(self, boot: boot, transaction: transaction)
        do {
            while try await creation.advance(using: unpacker) {}
            return try creation.finish()
        } catch {
            // A failed rename may already have taken effect. Re-read the
            // indexed owner before deciding whether compensation is safe.
            if let disk = try creation.resolveFailure() { return disk }
            throw error
        }
    }

    /// The daemon calls this under its exclusive home lock, before admitting writers.
    static func resumeCreations(in home: URL, project: String) throws {
        let root = home.appendingPathComponent("containers")
        guard try isDirectory(root) else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard names.contains(where: { $0.hasPrefix(".creating-") }) else { return }

        for files in try existing(in: home, project: project) {
            let entry = try files.db.read { try $0.inspect(files.index) }
            guard case .available(let intent) = entry,
                intent.pendingCreation == true, !intent.deleting
            else { continue }
            try files.resumeCreation(intent)
        }
    }

    func resumeCreation(_ intent: Intent) throws {
        let paths = PreparationPaths(root: root, id: intent.id)
        guard try Self.isDirectory(root), try Self.isDirectory(paths.stage) else { return }
        let state = try paths.observation(indexed: true)
        guard state.decide(.recover) == .perform(.publish),
            intent.pendingCreation == true, !intent.deleting
        else { throw Problem("Conflicting creation: \(service)") }
        try publishCreation(intent)
    }

    func publishCreation(_ intent: Intent) throws {
        try DiskExclusion.withLock(intent.id) {
            let owner = try db.read { rows in
                guard let metadata = try projectMetadata(in: rows), try rows.get(index) == intent,
                    intent.pendingCreation == true, !intent.deleting
                else { throw Problem("Disk registration changed: \(service)") }
                try rows.checkDisk(intent, project: metadata.id, service: service)
                return metadata.id
            }
            let paths = PreparationPaths(root: root, id: intent.id)
            try verifyCreation(intent, owner: owner, paths: paths)
            try paths.publish(intent)
        }
    }

    /// This is evidence for inventory only. No caller receives a live path.
    func hasRegisteredStage(_ intent: Intent, owner: ProjectID) throws -> Bool {
        guard intent.pendingCreation == true, !intent.deleting else { return false }
        let paths = PreparationPaths(root: root, id: intent.id)
        guard try Self.isDirectory(paths.stage) else { return false }

        do {
            try verifyCreation(intent, owner: owner, paths: paths)
            return true
        } catch {
            // Publication may move the directory during the read. Verify
            // the final location through the ordinary indexed reader.
            if try paths.observation(indexed: true) == .prepared { return false }
            throw error
        }
    }

    private func verifyCreation(_ intent: Intent, owner: ProjectID, paths: PreparationPaths) throws {
        guard try paths.observation(indexed: true) == .registered,
            try StorageIdentity(in: paths.stage) == intent.storage
        else { throw Problem("Staged container owner changed: \(intent.id)") }

        let config = paths.stage.appendingPathComponent("config.json")
        _ = try FileIdentity(config, type: S_IFREG)
        let saved = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: config))
        guard saved.id == intent.id, saved.projectID == owner,
            try saved.matches(intent.configurationDigest),
            saved.project == project, saved.service == service
        else { throw Problem("Staged configuration changed: \(service)") }

        let contents = try FileManager.default.contentsOfDirectory(atPath: paths.stage.path)
        guard Set(contents) == ["rootfs.ext4", "config.json"] else {
            throw Problem("Unexpected creation contents: \(service)")
        }
    }

    /// Only a recorded scratch directory with no published or retired
    /// owner can be discarded. The directory name is only a lookup key.
    @discardableResult
    static func discardAbandonedCreations(in home: URL) throws -> [String: Problem] {
        var issues = [String: Problem]()
        let journal = RetirementJournal(home: home)
        for (id, operation) in try journal.staging() {
            do { try journal.discardStage(id, operation: operation, scope: .startup) } catch {
                issues["@disk/\(id)"] = Problem("Staging cleanup pending: \(error)")
            }
        }
        return issues
    }
}

extension RetirementJournal {
    func staging() throws -> [ContainerID: TransactionID] {
        try db.read { rows in
            var keys = [ContainerID: TransactionID]()
            for name in try rows.keys(StagedDisk.namespace) {
                let key = Key<StagedDisk>(StagedDisk.namespace, name)
                if case .available(let saved) = try rows.inspect(key), saved.key.name == name {
                    keys[saved.id] = saved.operation
                }
            }
            return keys
        }
    }

    func discardStage(_ id: ContainerID, operation: TransactionID) throws {
        try discardStage(id, operation: operation, scope: .orphan)
    }

    fileprivate func discardStage(_ id: ContainerID, operation: TransactionID, scope: StagedDisk.Scope) throws
    {
        try DiskExclusion.withLock(id) {
            let key = Key<StagedDisk>(StagedDisk.namespace, id.description)
            guard let saved = try db.read({ try $0.get(key) }),
                saved.id == id, saved.operation == operation,
                try saved.hasNoOwner(in: db, scope: scope)
            else { return }
            let paths = PreparationPaths(root: root, id: id)
            switch try paths.observation(indexed: false) {
            case .empty: break
            case .abandoned: try paths.discard(saved)
            default: throw Problem("Conflicting staging location")
            }
            try saved.forget(in: db, scope: scope)
        }
    }
}


/// Only the lookup keys and a commitment to the intended configuration
/// belong in SQLite, even before the unpacker produces its first file.
struct CreationOrigin: Codable, Equatable {
    let project: String
    let projectID: ProjectID
    let service: String
    let id: ContainerID
    let configurationDigest: Data

    init(_ config: Configuration) throws {
        project = config.project
        projectID = config.projectID
        service = config.service
        id = config.id
        configurationDigest = try config.digest()
    }
}


struct StagedDisk: Codable, Equatable {
    static let namespace = "staged-disks"
    let id: ContainerID
    let operation: TransactionID
    let directory: FileIdentity
    var origin: CreationOrigin?
    var disk: FileIdentity?
    var configuration: FileIdentity?

    var key: Key<Self> { Key(Self.namespace, id.description) }

    fileprivate func claiming(_ file: FileHandle, in folder: URL) throws -> Self {
        let actual = try StorageIdentity(in: folder)
        var info = stat()
        guard disk == nil, configuration == nil, directory == actual.directory,
            fstat(file.fileDescriptor, &info) == 0,
            actual.disk == FileIdentity(device: info.st_dev, inode: info.st_ino)
        else { throw Problem("Unconfirmed unpack output changed") }
        var claimed = self
        claimed.disk = actual.disk
        return claimed
    }

    enum Scope {
        case creator, startup, orphan
    }

    fileprivate func hasNoOwner(in db: Database, scope: Scope = .creator) throws -> Bool {
        try db.read { rows in
            try rows.get(key) == self && canDiscard(in: rows, scope: scope)
        }
    }

    fileprivate func forget(in db: Database, scope: Scope = .creator) throws {
        try db.update { rows in
            guard try canDiscard(in: rows, scope: scope) else { throw Problem("Staging ownership changed") }
            try rows.replace(key, matching: self, with: nil)
        }
    }

    func canDiscard(in rows: Records, scope: Scope = .creator) throws -> Bool {
        guard let origin, origin.id == id,
            try rows.select(
                """
                SELECT container_id FROM disks WHERE container_id=? OR directory=? OR disk=?
                UNION SELECT id FROM retirements WHERE id=? OR directory=? OR disk=?
                UNION SELECT key FROM records WHERE container_id=? OR retirement_id=?
                UNION SELECT container_id FROM launch_deliveries
                    WHERE container_id=? AND state='reserved' AND absence_epoch IS NULL
                """,
                [
                    id.description, directory.storageKey, disk?.storageKey ?? "",
                    id.description, directory.storageKey, disk?.storageKey ?? "",
                    id.description, id.description, id.description,
                ]
            ).isEmpty
        else { return false }
        // Relational absence alone does not discharge a surviving payload.
        for name in try rows.keys("projects") {
            guard case .available(let project) = try rows.inspect(Key<ProjectMetadata>("projects", name)),
                project.inventory?.containers.values.contains(id) != true,
                project.state.containers?.values.contains(id) != true
            else { return false }
        }
        for name in try rows.keys("operations") {
            guard case .available(let op) = try rows.inspect(Key<Operation>("operations", name))
            else { return false }
            if op.change.id == operation || op.creating?.values.contains(id) == true {
                guard scope != .orphan, !op.committed, op.change.id == operation,
                    op.change.desired?.id == origin.projectID, op.change.project == origin.project,
                    op.creating?[origin.service] == id
                else { return false }
            }
        }
        let owners = try rows.select(
            "SELECT namespace,key FROM records WHERE namespace LIKE 'containers/%' OR namespace='retired-disks'"
        )
        for row in owners {
            let owner: (ContainerID, StorageIdentity)
            if row[0] == DiskRetirement.namespace {
                guard case .available(let item) = try rows.inspect(Key<DiskRetirement>(row[0], row[1]))
                else { return false }
                owner = (item.id, item.storage)
            } else {
                guard case .available(let item) = try rows.inspect(Key<Intent>(row[0], row[1]))
                else { return false }
                owner = (item.id, item.storage)
            }
            if owner.0 == id || owner.1.directory == directory || owner.1.disk == disk { return false }
        }
        let registrations = try rows.select(
            """
            SELECT id FROM containers WHERE id=?
            UNION SELECT container_id FROM service_bindings WHERE container_id=?
            UNION SELECT container_id FROM operation_participants WHERE container_id=?
            UNION SELECT id FROM operations WHERE id=?
            """,
            [id.description, id.description, id.description, operation.description]
        )
        if registrations.isEmpty { return true }
        guard scope != .orphan, try rows.reserved(origin, by: operation) else { return false }
        if scope == .startup {
            // Only unversioned legacy operations lack a live candidate.
            // A current candidate retains its materialization until withdrawal.
            let key = try rows.select("SELECT record_key FROM operations WHERE id=?", [operation.description])
            guard let name = key.first?.first,
                let op = try rows.get(Key<Operation>("operations", name)), op.intent == nil,
                op.change.id == operation, op.creating?[origin.service] == id
            else { return false }
        }
        return true
    }

    func matches(_ folder: URL) throws -> Bool {
        guard try FileIdentity(folder, type: S_IFDIR) == directory else { return false }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        for name in names {
            let expected: FileIdentity?
            switch name {
            case "rootfs.ext4": expected = disk
            case "config.json": expected = configuration
            default: return false
            }
            guard let expected,
                try FileIdentity(folder.appendingPathComponent(name), type: S_IFREG) == expected
            else { return false }
            if name == "config.json" {
                let data = try Data(contentsOf: folder.appendingPathComponent(name))
                let saved = try JSONDecoder().decode(Configuration.self, from: data)
                guard try CreationOrigin(saved) == origin else { return false }
            }
        }
        return true
    }
}


private struct PreparationPaths {
    let stage: URL
    let live: URL
    let trash: URL

    init(root: URL, id: ContainerID) {
        stage = root.appendingPathComponent(".creating-\(id)")
        live = root.appendingPathComponent(id.description)
        trash = root.appendingPathComponent(".deleting-\(id)")
    }

    func observation(indexed: Bool) throws -> DiskCreation {
        guard try ContainerFiles.isDirectory(stage.deletingLastPathComponent()),
            try !ContainerFiles.isDirectory(trash)
        else { return .conflict }
        return try DiskCreation(
            indexed: indexed,
            staged: ContainerFiles.isDirectory(stage),
            published: ContainerFiles.isDirectory(live)
        )
    }

    func publish(_ intent: Intent) throws {
        guard try observation(indexed: true) == .registered, try StorageIdentity(in: stage) == intent.storage
        else {
            throw Problem("Staged container owner changed: \(intent.id)")
        }
        try FileManager.default.moveItem(at: stage, to: live)
    }

    func discard(_ receipt: StagedDisk) throws {
        guard try observation(indexed: false).decide(.recover) == .perform(.discardStage) else {
            throw Problem("Conflicting staging directory")
        }
        guard try receipt.matches(stage) else { throw Problem("Staging contents changed") }
        let disk = stage.appendingPathComponent("rootfs.ext4")
        let lock =
            try FileManager.default.fileExists(atPath: disk.path)
            ? receipt.disk?.lockDisk(at: disk) : nil
        defer { try? lock?.close() }
        for (name, expected) in [("rootfs.ext4", receipt.disk), ("config.json", receipt.configuration)] {
            guard let expected else { continue }
            let file = stage.appendingPathComponent(name)
            guard try FileIdentity(stage, type: S_IFDIR) == receipt.directory
            else {
                throw Problem("Staging directory changed")
            }
            if !FileManager.default.fileExists(atPath: file.path) { continue }
            guard try FileIdentity(file, type: S_IFREG) == expected, unlink(file.path) == 0 else {
                throw Problem("Cannot discard staged \(name)")
            }
        }
        guard try FileIdentity(stage, type: S_IFDIR) == receipt.directory, rmdir(stage.path) == 0 else {
            throw Problem("Cannot discard staging directory")
        }
    }
}


struct DiskPreparation {
    private let files: ContainerFiles
    private let config: Configuration
    private let origin: CreationOrigin
    private let operation: TransactionID
    private let paths: PreparationPaths
    private var directory: FileIdentity?
    private var staged: StagedDisk?
    private var unpacked: StorageIdentity?
    private var registration: Intent?
    private(set) var phase = DiskCreation.empty

    var id: ContainerID { config.id }

    init(_ files: ContainerFiles, boot: BootConfig, transaction: TransactionID) throws {
        guard case .absent = try files.inspect() else {
            throw Problem("Storage already exists: \(files.service)")
        }
        let (id, projectID) = try files.db.read { rows in
            guard let metadata = try rows.get(files.projectKey), !metadata.retiring,
                let pending = try files.projectOperation(in: rows), pending.change.project == files.project,
                pending.change.id == transaction, !pending.committed,
                try rows.acceptsCreation(transaction),
                pending.change.desired?.id == metadata.id, let planned = pending.creating?[files.service]
            else { throw Problem("Missing creation reservation: \(files.service)") }
            return (planned, metadata.id)
        }
        self.files = files
        self.config = Configuration(
            project: files.project,
            projectID: projectID,
            service: files.service,
            id: id,
            boot: boot
        )
        origin = try CreationOrigin(config)
        self.operation = transaction
        paths = PreparationPaths(root: files.root, id: id)
        try adoptMaterialization()
    }

    private mutating func adoptMaterialization() throws {
        let key = Key<StagedDisk>(StagedDisk.namespace, id.description)
        guard let saved = try files.db.read({ try $0.get(key) }) else { return }
        let folder = paths.stage
        let configuration = folder.appendingPathComponent("config.json")
        guard saved.id == id, saved.operation == operation, saved.configuration != nil,
            saved.origin == origin,
            try files.db.read({ try $0.reserved(origin, by: operation) }), try saved.matches(folder),
            try paths.observation(indexed: false) == .abandoned
        else { throw Problem("Staging reservation changed") }

        try files.checkFile(configuration)
        let physical = try StorageIdentity(in: folder)
        guard physical.directory == saved.directory, physical.disk == saved.disk,
            try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: configuration)) == config
        else { throw Problem("Staging evidence changed") }

        staged = saved
        directory = saved.directory
        unpacked = physical
        phase = .configured
    }

    mutating func advance(using unpacker: any DiskUnpacker) async throws -> Bool {
        let effect: DiskCreation.Effect
        switch phase.decide(.prepare) {
        case .done: return false
        case .reject: throw Problem("Invalid creation state")
        case .perform(let next): effect = next
        }
        if effect != .publish && effect != .register {
            let key = Key<StagedDisk>(StagedDisk.namespace, id.description)
            try files.db.read { rows in
                guard try rows.acceptsCreation(operation), try rows.reserved(origin, by: operation),
                    try rows.get(key) == staged
                else { throw Problem("Staging reservation changed") }
            }
        }
        if let directory { try verify(directory) }

        switch effect {
        case .createStage:
            try FileManager.default.createDirectory(
                at: files.root,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard try ContainerFiles.isDirectory(files.root), try paths.observation(indexed: false) == .empty
            else { throw Problem("Invalid container directory") }
            try FileManager.default.createDirectory(at: paths.stage, withIntermediateDirectories: false)
            let folder = try FileIdentity(paths.stage, type: S_IFDIR)
            directory = folder
            try remember(StagedDisk(id: id, operation: operation, directory: folder, origin: origin))
        case .unpack:
            guard let staged, try staged.matches(paths.stage) else {
                throw Problem("Occupied staging directory")
            }
            let disk = DiskDestination(path: paths.stage.appendingPathComponent("rootfs.ext4")) {
                [files, paths, origin, operation] file in
                let claimed = try staged.claiming(file, in: paths.stage)
                // Withdrawal revokes writing. It still owns the file that
                // was opened before we could observe the new decision.
                let mayWrite = try files.db.update { rows in
                    guard try rows.reserved(origin, by: operation) else {
                        throw Problem("Staging reservation changed")
                    }
                    try rows.replace(claimed.key, matching: staged, with: claimed)
                    return try rows.acceptsCreation(operation)
                }
                guard mayWrite else { throw Problem("Disk creation withdrawn") }
            }
            let output: FileHandle
            do {
                output = try await unpacker.unpack(config.boot, to: disk)
            } catch let failure as UnconfirmedDiskOutput {
                try recordOutput(failure.file)
                throw failure.cause
            }
            try recordOutput(output)
            try Task.checkCancellation()
        case .writeConfiguration:
            guard var receipt = staged, try receipt.matches(paths.stage) else {
                throw Problem("Staging contents changed")
            }
            try JSONEncoder().encode(config).write(
                to: paths.stage.appendingPathComponent("config.json"),
                options: .withoutOverwriting
            )
            receipt.configuration = try FileIdentity(
                paths.stage.appendingPathComponent("config.json"),
                type: S_IFREG
            )
            try remember(receipt)
        case .register:
            try DiskExclusion.withLock(id) { try register() }
        case .publish:
            guard let registration else { throw Problem("Disk registration missing") }
            try files.publishCreation(registration)
        case .discardStage:
            throw Problem("Cannot discard an active creation")
        }
        try phase.confirm(effect, for: .prepare)
        return true
    }

    private func verify(_ expected: FileIdentity) throws {
        guard try FileIdentity(paths.stage, type: S_IFDIR) == expected else {
            throw Problem("Creation owner changed")
        }
        if let unpacked, try StorageIdentity(in: paths.stage) != unpacked {
            throw Problem("Unpacked disk changed during creation")
        }
    }

    private mutating func recordOutput(_ output: FileHandle) throws {
        defer { try? output.close() }
        guard let staged else { throw Problem("Missing staging receipt") }
        let receipt = try staged.claiming(output, in: paths.stage)
        try files.db.read { rows in
            guard try rows.reserved(origin, by: operation), try rows.get(receipt.key) == receipt else {
                throw Problem("Unconfirmed staging owner")
            }
        }
        guard let disk = receipt.disk else { throw Problem("Missing disk identity") }
        self.staged = receipt
        unpacked = StorageIdentity(directory: receipt.directory, disk: disk)
    }

    private mutating func remember(_ next: StagedDisk) throws {
        try files.db.update { rows in
            guard try rows.reserved(origin, by: operation) else {
                throw Problem("Staging reservation changed")
            }
            try rows.replace(next.key, matching: staged, with: next)
        }
        staged = next
    }

    private mutating func register() throws {
        guard let unpacked else { throw Problem("Missing unpacked disk") }
        guard let staged, try staged.matches(paths.stage) else {
            throw Problem("Creation evidence changed")
        }
        var intent = Intent(
            id: id,
            storage: unpacked,
            configurationDigest: origin.configurationDigest,
            manuallyStopped: false,
            pendingCreation: true
        )
        try files.db.update { rows in
            let pending = try files.projectOperation(in: rows)
            guard try rows.get(files.projectKey)?.id == config.projectID,
                pending?.change.id == operation, pending?.committed != true,
                try rows.acceptsCreation(operation),
                try rows.reserved(origin, by: operation),
                pending?.creating?[files.service] == id,
                try rows.get(files.index) == nil
            else { throw Problem("Creation target changed: \(files.service)") }
            if pending?.intent?.operation != nil {
                guard pending?.launchRevisions?[files.service] == 1 else {
                    throw Problem("Missing creation head")
                }
                intent.head = CommandHead(revision: 1, operation: operation)
            }
            registration = intent
            try rows.replace(staged.key, matching: staged, with: nil)
            try rows.registerDisk(intent, project: config.projectID, service: files.service)
            try rows.put(files.index, intent)
        }
    }

    consuming func finish() throws -> Record {
        guard phase == .prepared, let record = try files.load(), record.id == id, record.boot == config.boot
        else {
            throw Problem("Unconfirmed disk creation")
        }
        return record
    }

    func resolveFailure() throws -> Record? {
        guard let directory else { return nil }
        return try DiskExclusion.withLock(id) { try recover(directory) }
    }

    private func recover(_ directory: FileIdentity) throws -> Record? {
        if let registration {
            let current = try files.db.read { try $0.get(files.index) }
            if current == registration {
                if try paths.observation(indexed: true) == .prepared {
                    guard let saved = try files.load(), saved.id == id, saved.boot == config.boot else {
                        throw Problem("Unconfirmed publication")
                    }
                    return saved
                }
                try verify(directory)
                guard try paths.observation(indexed: true) == .registered else {
                    throw Problem("Cannot determine published disk owner")
                }
                guard let staged, try staged.matches(paths.stage) else {
                    throw Problem("Unverified registered stage")
                }
                try files.db.update { rows in
                    try rows.replace(staged.key, matching: nil, with: staged)
                    try rows.checkDisk(registration, project: config.projectID, service: files.service)
                    try rows.replace(files.index, matching: registration, with: nil)
                    try rows.change("DELETE FROM disks WHERE container_id=?", [id.description])
                }
            } else if current?.id == id {
                throw Problem("Disk ownership changed during creation")
            }
        }
        try verify(directory)
        guard let staged, try staged.hasNoOwner(in: files.db) else {
            throw Problem("Unverified staging owner")
        }
        try paths.discard(staged)
        try staged.forget(in: files.db)
        return nil
    }
}


extension Records {
    fileprivate func reserved(_ source: CreationOrigin, by operation: TransactionID) throws -> Bool {
        try select(
            """
            SELECT p.name,c.project_id,c.service,b.reservation FROM containers c
            JOIN projects p ON p.id=c.project_id
            JOIN service_bindings b ON b.container_id=c.id AND b.project_id=c.project_id AND b.service=c.service
            JOIN operation_participants m ON m.live_id=c.id AND m.operation_id=b.reservation
              AND m.role='create' AND m.service=c.service AND m.project_id=c.project_id
            JOIN operations o ON o.id=m.operation_id AND o.committed=0
            WHERE c.id=?
            """,
            [source.id.description]
        ) == [[source.project, source.projectID.description, source.service, operation.description]]
    }

    fileprivate func acceptsCreation(_ id: TransactionID) throws -> Bool {
        try select(
            "SELECT id FROM operations WHERE id=? AND withdrawing=0 AND committed=0",
            [id.description]
        ) == [[id.description]]
    }
}
