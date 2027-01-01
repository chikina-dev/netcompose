import CryptoKit
import Domain
import Foundation
import Lifecycle
import NetworkAPI

struct Configuration: Codable, Equatable {
    let project: String
    let projectID: ProjectID
    let service: String
    let id: ContainerID
    let boot: BootConfig

    /// Configuration, including environment variables, stays in config.json.
    /// Include the immutable owner IDs and normalize dictionary key order.
    func digest() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try Data(SHA256.hash(data: encoder.encode(self)))
    }

    func matches(_ expected: Data?) throws -> Bool {
        guard let expected else { return false }
        return try digest() == expected
    }
}

struct Intent: Codable, Equatable {
    var launchGeneration: UUID?
    var head: CommandHead?
    var restart: RestartIntent?
    var history: RestartHistory?
    enum AllocationDispatch: Codable, Equatable {
        case reserved(UUID)
        case started(UUID)
        case unsent(UUID)
    }
    var allocationDispatch: AllocationDispatch?
    var networkRelease: NetworkRelease? {
        didSet {
            if oldValue != networkRelease { allocationDispatch = nil }
        }
    }
    var allocationPrerequisite: Date?
    var allocationAttempts: RecoveryAttempts?
    var hostReservations: [HostReservation]?
    var removalAttempts: RecoveryAttempts?
    let id: ContainerID
    let storage: StorageIdentity
    var configurationDigest: Data?
    var manuallyStopped: Bool
    var pendingCreation: Bool?
    var deleting = false
    var deletionID: TransactionID?
    var links: [Link] = []

    mutating func resetAllocation() {
        allocationPrerequisite = nil
        allocationAttempts = nil
        hostReservations = nil
    }
}


struct ContainerFiles: ContainerStorage {
    let home: URL
    let reviewClock: any LifecycleClock
    let project: String
    let service: String
    var db: Database { Database(home: home) }
    var index: Key<Intent> { Key("containers/" + project, service) }
    var projectKey: Key<ProjectMetadata> { Key("projects", project) }
    var operation: Key<Operation> { Key("operations", project) }

    var parent: URL { home.appendingPathComponent("projects/\(project)/containers") }
    var root: URL { home.appendingPathComponent("containers") }
    private var fm: FileManager { .default }

    var directory: URL {
        get throws {
            guard let id = try db.read({ try $0.get(index)?.id }) else {
                throw Problem("No container storage: \(service)")
            }
            return root.appendingPathComponent(id.description)
        }
    }

    init(
        home: URL,
        project: String,
        service: String,
        reviewClock: any LifecycleClock = ContinuousClock()
    ) throws {
        self.reviewClock = reviewClock
        for value in [project, service] {
            guard value.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil else {
                throw Problem("Invalid project or service name: \(value)")
            }
        }
        self.home = home
        self.project = project
        self.service = service
    }

    static func existing(in home: URL) throws -> [Self] {
        try Database(home: home).read { try $0.projectNames() }.flatMap {
            try existing(in: home, project: $0)
        }
    }

    static func existing(in home: URL, project: String) throws -> [Self] {
        try Database(home: home).read { records in
            try records.keys("containers/" + project).map {
                try Self(home: home, project: project, service: $0)
            }
        }
    }


    // lstat rejects aliases even when a link points to a nonexistent target.
    static func isDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw Problem("Cannot inspect \(url.lastPathComponent)")
        }

        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw Problem("Unexpected directory or owner: \(url.lastPathComponent)")
        }

        return true
    }

    func checkAncestors() throws {
        let project = parent.deletingLastPathComponent()
        for path in [project.deletingLastPathComponent(), project, parent] {
            guard try Self.isDirectory(path) else { return }
        }
    }

    func checkFile(_ path: URL) throws {
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1
        else {
            throw Problem("Invalid container file: \(service)/\(path.lastPathComponent)")
        }
    }


    func observeStorage() -> Storage {
        do { return try checkedStorage() } catch { return .blocked(.unverified(String(describing: error))) }
    }

    private func checkedStorage() throws -> Storage {
        try checkAncestors()
        let (intent, metadata) = try db.read { rows in
            let intent = try rows.get(index)
            let metadata = try rows.get(projectKey)
            if intent == nil {
                let disks = try rows.select(
                    """
                    SELECT c.id FROM containers c JOIN disks d ON d.container_id=c.id
                    JOIN projects p ON p.id=c.project_id
                    WHERE p.name=? AND c.service=?
                    """,
                    [project, service]
                )
                guard disks.isEmpty, metadata?.inventory?.containers[service] == nil else {
                    throw Problem("Missing container record for \(project)/\(service)")
                }
            }
            if let intent, let metadata {
                try rows.checkDisk(intent, project: metadata.id, service: service)
                if !intent.deleting { try rows.verifyRetryWindow(of: intent) }
                if intent.pendingCreation != true && !intent.deleting {
                    guard try rows.membership(of: metadata, named: project)[service] == .assigned(intent.id)
                    else { throw Problem("Missing disk assignment") }
                } else {
                    try rows.checkProject(metadata, named: project)
                }
            }
            return (intent, metadata)
        }
        guard let intent else {
            try Self.requireIndexedStorage(in: home, project: project)
            let old = parent.appendingPathComponent(service)
            if try Self.isDirectory(old),
                fm.fileExists(atPath: old.appendingPathComponent("config.json").path)
                    || fm.fileExists(atPath: old.appendingPathComponent("rootfs.ext4").path)
            {
                throw Problem("Unmigrated container: \(project)/\(service)")
            }
            return .absent
        }

        guard let metadata else { throw Problem("Missing project") }
        return try indexedStorage(intent, projectID: metadata.id)
    }

    /// Inventory and local inspection must verify the same physical owner.
    /// A directory walk cannot discover a file that is no longer there.
    func verifyIndexedStorage(_ intent: Intent, projectID: ProjectID) throws {
        try checkAncestors()
        if try hasRegisteredStage(intent, owner: projectID) { return }
        _ = try indexedStorage(intent, projectID: projectID)
    }

    private func indexedStorage(_ intent: Intent, projectID: ProjectID) throws -> Storage {
        let phase = try removalPhase(intent)
        let name = phase == .moved ? ".deleting-\(intent.id)" : intent.id.description
        let folder = root.appendingPathComponent(name)
        guard phase != .conflict,
            try FileIdentity(folder, type: S_IFDIR) == intent.storage.directory
        else { throw Problem("Missing or replaced storage: \(service)") }
        let config = folder.appendingPathComponent("config.json")
        try checkFile(config)
        let saved = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: config))
        guard saved.id == intent.id, saved.projectID == projectID,
            try saved.matches(intent.configurationDigest),
            saved.project == project, saved.service == service
        else { throw Problem("Unrecognized format or owner: \(service)") }

        let record = Record(
            id: saved.id,
            service: service,
            boot: saved.boot,
            manuallyStopped: intent.manuallyStopped,
            pendingCreation: intent.pendingCreation
        )
        // A pending deletion can be reported even if its disk was replaced.
        // Retirement revalidates the physical disk before moving or committing it.
        if intent.deleting { return .blocked(.retiring(record)) }
        guard try StorageIdentity(in: folder) == intent.storage else {
            throw Problem("Replaced disk: \(service)")
        }
        return .indexed(record)
    }

    func load() throws -> Record? {
        let storage = try inspect()
        if storage.removing { throw Problem("Removal of \(service) is unfinished. Retry down.") }
        return storage.record
    }

    func directory(for record: Record) throws -> URL {
        guard try load() == record else { throw Problem("Storage owner changed: \(service)") }
        return root.appendingPathComponent(record.id.description)
    }

    /// A terminated process can leave its Virtualization service holding
    /// the writable disk. Probe the actual file, without taking its lock.
    func availableDirectory(for record: Record) throws -> URL? {
        let folder = try directory(for: record)
        let path = folder.appendingPathComponent("rootfs.ext4")
        let fd = open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem("Cannot observe disk for \(service)") }
        defer { close(fd) }

        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &lock) != -1 else { throw Problem("Cannot verify disk use for \(service)") }
        return lock.l_type == F_UNLCK ? folder : nil
    }

    func owns(_ record: Record, projectID: ProjectID?) throws -> Bool {
        guard try inspect().record == record else { return false }
        guard let projectID else { return true }
        return try db.read { try $0.get(projectKey)?.id == projectID }
    }

    func openLogs() throws -> (FileHandle, FileHandle) {
        try checkLogAccess(.read)

        let path = try directory
        return try (
            LogAccess.read.open(path.appendingPathComponent("stdout.log")),
            LogAccess.read.open(path.appendingPathComponent("stderr.log"))
        )
    }


    func remove(_ request: consuming DiskRemovalPermit) throws {
        try remove(request.record)
    }

    func remove(_ record: Record) throws {
        let key = Key<DiskRetirement>(DiskRetirement.namespace, record.id.description)
        if let receipt = try db.read({ try $0.get(key) }) {
            guard receipt.id == record.id, receipt.project == project, receipt.service == service else {
                throw Problem("Retirement owner changed")
            }
            do {
                try RetirementJournal(home: home, clock: reviewClock).reclaim(
                    receipt.resourceKey,
                    under: .automatic
                )
            } catch {
                throw PendingDiskRemoval(id: record.id, reason: String(describing: error))
            }
            return
        }
        guard let intent = try db.read({ try $0.get(index) }), intent.id == record.id else {
            throw Problem("Removal owner changed")
        }
        try retire(intent, expected: record)
    }
}
