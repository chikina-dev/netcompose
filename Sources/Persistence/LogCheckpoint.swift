import Domain
import Foundation
import Lifecycle

/// Keep a rollback boundary only while an existing disk participates in an unpublished up.
struct LogCheckpoint: Codable, Equatable {
    struct Stream: Codable, Equatable {
        let identity: FileIdentity
        let length: off_t

        init(_ url: URL) throws {
            let handle = try LogAccess.checkpoint.open(url)
            defer { try? handle.close() }
            let info = try LogAccess.inspect(handle)
            identity = FileIdentity(device: info.st_dev, inode: info.st_ino)
            length = info.st_size
        }

        func restore(_ url: URL) throws {
            let handle = try LogAccess.restore.open(url)
            defer { try? handle.close() }
            let info = try LogAccess.inspect(handle)
            guard info.st_dev == identity.device, info.st_ino == identity.inode,
                length >= 0, info.st_size >= length
            else { throw Problem("Unpublished log replaced: \(url.lastPathComponent)") }
            try handle.truncate(atOffset: UInt64(length))
            try handle.synchronize()
        }

        func verifyRestored(_ url: URL) throws {
            let handle = try LogAccess.restore.open(url)
            defer { try? handle.close() }
            let info = try LogAccess.inspect(handle)
            guard info.st_dev == identity.device, info.st_ino == identity.inode,
                length >= 0, info.st_size == length
            else { throw Problem("Log changed during rollback: \(url.lastPathComponent)") }
        }

    }

    let stdout: Stream
    let stderr: Stream
    // Two consecutive checkpoints may have identical streams and lengths.
    // Old databases have no nonce until the next checkpoint is created.
    var revision: UUID?

    static func key(_ id: ContainerID) -> Key<Self> { Key("unpublished-logs", id.description) }
}


extension ContainerFiles {
    func checkpointLogs(_ request: consuming LogCapture) throws -> UUID {
        try checkpointLogs(request.record, transaction: request.transaction)
    }

    func restoreLogs(_ request: consuming LogRollback) throws {
        try restoreLogs(request.id)
    }

    @discardableResult
    func checkpointLogs(_ record: Record, transaction: TransactionID? = nil) throws -> UUID {
        guard try load() == record else { throw Problem("Log owner changed") }
        let folder = try directory
        let revision = UUID()
        let checkpoint = try LogCheckpoint(
            stdout: .init(folder.appendingPathComponent("stdout.log")),
            stderr: .init(folder.appendingPathComponent("stderr.log")),
            revision: revision
        )
        let key = LogCheckpoint.key(record.id)
        try db.update { rows in
            guard try rows.get(index)?.id == record.id, try rows.get(key) == nil else {
                throw Problem("Unfinished log rollback: \(service)")
            }
            if let transaction {
                let operation = try operationKey(transaction, in: rows)
                guard let candidate = try rows.get(operation), !candidate.committed,
                    candidate.change.id == transaction, candidate.change.project == project
                else { throw UnknownDecision(transaction: transaction) }
                if let intent = candidate.intent {
                    let current = try rows.candidateStatus(candidate, intent: intent)
                    guard current.decision == .open, intent.action == .up,
                        let member = current.status.members[service], member.target.id == record.id,
                        member.disk == .checkpoint
                    else { throw Problem("Missing log checkpoint demand") }
                }
            }
            try rows.saveEvidence(key, checkpoint)
        }
        return revision
    }

    func logsPending(_ id: ContainerID) throws -> Bool {
        try db.read { try $0.get(LogCheckpoint.key(id)) != nil }
    }

    func restoreLogs(_ id: ContainerID) throws {
        guard var restoration = try LogRestoration(self, id: id) else { return }
        while !restoration.finished { try restoration.advance() }
    }

    func checkLogAccess(_ input: LogRecovery.Input, stopped: ContainerID? = nil) throws {
        let pending = try db.read { rows -> ContainerID? in
            guard let current = try rows.get(index),
                try rows.get(LogCheckpoint.key(current.id)) != nil
            else { return nil }
            return current.id
        }
        let recovery = LogRecovery(hasCheckpoint: pending != nil)
        if recovery.decide(input) == .allow { return }
        guard input == .launch, let pending, pending == stopped else {
            throw Problem("Unfinished log rollback: \(service)")
        }
        // Survey may select a stopped owner for disk reconciliation.
        // It has no permission to truncate a stream.
    }

    static func hasUnpublishedLogs(in home: URL) throws -> Bool {
        try Database(home: home).read { try !$0.keys("unpublished-logs").isEmpty }
    }

    func resumeLogRollback() throws {
        let id = try db.read { rows -> ContainerID? in
            // The committed inventory can route a checkpoint without decoding unrelated indexes.
            if let inventory = try rows.get(projectKey)?.inventory,
                let owner = inventory.containers[service], try rows.get(LogCheckpoint.key(owner)) == nil
            {
                return nil
            }
            guard let intent = try rows.get(index), !intent.deleting else { return nil }
            return intent.id
        }
        if let id { try restoreLogs(id) }
    }
}


/// Only a successful final transaction releases both streams for the next writer.
struct LogRestoration {
    private let files: ContainerFiles
    private let id: ContainerID
    private let folder: URL
    private let storage: StorageIdentity
    private let checkpoint: LogCheckpoint
    private var recovery = LogRecovery(hasCheckpoint: true)

    var finished: Bool { recovery == .clear }

    init?(_ files: ContainerFiles, id: ContainerID) throws {
        guard let checkpoint = try files.db.read({ try $0.get(LogCheckpoint.key(id)) }) else { return nil }
        guard try files.load()?.id == id else { throw Problem("Log owner changed") }
        self.files = files
        self.id = id
        self.folder = try files.directory
        self.storage = try StorageIdentity(in: folder)
        self.checkpoint = checkpoint
    }

    mutating func advance() throws {
        try recovery.advance { [files, id, folder, storage, checkpoint] effect in
            try DiskExclusion.withLock(id) {
                let key = LogCheckpoint.key(id)
                func verify(_ rows: Records) throws {
                    guard let intent = try rows.get(files.index), intent.id == id, !intent.deleting,
                        intent.storage == storage, try rows.get(key) == checkpoint,
                        let project = try rows.get(files.projectKey),
                        try rows.select(
                            "SELECT container_id FROM records WHERE namespace=? AND key=?",
                            [key.namespace, key.name]
                        ) == [[id.description]]
                    else {
                        throw Problem("Log checkpoint changed")
                    }
                    try rows.checkDisk(intent, project: project.id, service: files.service)
                }
                try files.db.read(verify)
                guard try ContainerFiles.isDirectory(files.root),
                    try StorageIdentity(in: folder) == storage
                else { throw Problem("Log owner changed") }
                let lock = try storage.disk.lockDisk(at: folder.appendingPathComponent("rootfs.ext4"))
                defer { try? lock.close() }
                let output = folder.appendingPathComponent("stdout.log")
                let error = folder.appendingPathComponent("stderr.log")
                switch effect {
                case .restoreOutput: try checkpoint.stdout.restore(output)
                case .restoreError: try checkpoint.stderr.restore(error)
                case .clearCheckpoint:
                    try checkpoint.stdout.verifyRestored(output)
                    try checkpoint.stderr.verifyRestored(error)
                    try files.db.update { rows in
                        try verify(rows)
                        try rows.saveEvidence(key, nil)
                    }
                }
            }
        }
    }
}
