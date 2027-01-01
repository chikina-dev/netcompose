import Domain
import Foundation
import Synchronization

/// The daemon owns the home lock. Within that process, serialize by physical
/// UID across the read, filesystem effect and conditional receipt write.
/// Never acquire a disk while holding a database transaction.
enum DiskExclusion {
    private struct Slot {
        let lock = NSLock()
        var users = 0
    }
    private static let slots = Mutex([ContainerID: Slot]())

    static func withLock<T>(_ id: ContainerID, _ body: () throws -> T) rethrows -> T {
        try withLocks([id], body)
    }

    static func withLocks<T>(_ ids: [ContainerID], _ body: () throws -> T) rethrows -> T {
        guard !ids.isEmpty else { return try body() }
        let ordered = Set(ids).sorted { $0.description < $1.description }
        let locks = slots.withLock { registry in
            ordered.map { id in
                registry[id, default: Slot()].users += 1
                return registry[id, default: Slot()].lock
            }
        }
        for lock in locks { lock.lock() }
        defer {
            for lock in locks.reversed() { lock.unlock() }
            slots.withLock { registry in
                for id in ordered {
                    registry[id]?.users -= 1
                    if registry[id]?.users == 0 { registry[id] = nil }
                }
            }
        }
        return try body()
    }
}

/// Track the physical files in a live controller and through interrupted deletion.
/// A normal daemon restart discovers the files again from the saved config.
struct FileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

extension FileIdentity {
    /// Keep the same descriptor locked across the physical change. Virtualization
    /// can retain an open-file-description lock after its daemon has exited.
    func lockDisk(at url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { throw Problem("Disk busy or unavailable: \(url.path)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
            try FileIdentity(url, type: S_IFREG) == self
        else {
            try? handle.close()
            throw Problem("Disk changed while locking: \(url.path)")
        }
        return handle
    }

    init(_ url: URL, type: mode_t) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == type, info.st_uid == geteuid(),
            type != S_IFREG || info.st_nlink == 1
        else { throw Problem("Invalid container storage: \(url.lastPathComponent)") }
        device = info.st_dev
        inode = info.st_ino
    }
}

struct StorageIdentity: Codable, Equatable, Sendable {
    let directory: FileIdentity
    let disk: FileIdentity
}

extension StorageIdentity {
    init(in folder: URL) throws {
        directory = try FileIdentity(folder, type: S_IFDIR)
        disk = try FileIdentity(folder.appendingPathComponent("rootfs.ext4"), type: S_IFREG)
    }
}


protocol RetirementIdentity {
    var id: ContainerID { get }
    var storage: StorageIdentity { get }
}

struct DeletionDecision: ~Copyable {
    private let id: ContainerID
    private let expected: StorageIdentity

    init(_ retirement: some RetirementIdentity) {
        id = retirement.id
        expected = retirement.storage
    }

    consuming func retire(in root: URL) throws -> RetiredDisk {
        try RetiredDisk(root: root, id: id, expected: expected)
    }

    consuming func resume(in root: URL) throws -> RetiredDisk {
        try RetiredDisk(resuming: id, expected: expected, in: root)
    }
}


/// The same path is used for a new retirement and for a retry after a crash.
protocol RetirementManifest: RetirementIdentity {
    var logs: [String: FileIdentity] { get }
    var configuration: FileIdentity? { get }
    func verifyConfiguration(in folder: URL) throws
}

struct RetiredDisk: ~Copyable {
    private let id: ContainerID
    private let trash: URL
    private let expected: StorageIdentity

    fileprivate init(root: URL, id: ContainerID, expected: StorageIdentity) throws {
        self.id = id
        self.expected = expected
        trash = root.appendingPathComponent(".deleting-\(id)")
        let live = root.appendingPathComponent(id.description)

        guard try Self.isDirectory(root) else { throw Problem("Missing storage directory") }
        guard try !Self.isDirectory(root.appendingPathComponent(".creating-\(id)")) else {
            throw Problem("Conflicting staged disk: \(id)")
        }
        if try Self.isDirectory(live) {
            guard try !Self.isDirectory(trash) else { throw Problem("Conflicting retirement paths") }
            guard try StorageIdentity(in: live) == expected else {
                throw Problem("Refusing to retire a replacement disk: \(id)")
            }
            guard access(live.path, W_OK) == 0 else { throw Problem("Cannot delete storage: \(id)") }
            let lock = try expected.disk.lockDisk(at: live.appendingPathComponent("rootfs.ext4"))
            defer { try? lock.close() }
            try FileManager.default.moveItem(at: live, to: trash)
        }
    }

    fileprivate init(resuming id: ContainerID, expected: StorageIdentity, in root: URL) throws {
        guard try Self.isDirectory(root),
            try !Self.isDirectory(root.appendingPathComponent(".creating-\(id)")),
            try !Self.isDirectory(root.appendingPathComponent(id.description))
        else { throw Problem("Retired disk has an unexpected live path: \(id)") }
        self.id = id
        self.expected = expected
        trash = root.appendingPathComponent(".deleting-\(id)")
    }

    /// Check the entire set before removing its first member. A crash may
    /// leave any suffix of the ordered removal in the original directory.
    @discardableResult
    static func verifyContents(of trash: URL, expected: StorageIdentity) throws -> [(URL, FileIdentity)]? {
        guard try Self.isDirectory(trash) else { return nil }
        guard try FileIdentity(trash, type: S_IFDIR) == expected.directory else {
            throw Problem("Refusing to delete replacement directory")
        }

        let names = ["rootfs.ext4", "stdout.log", "stderr.log", "config.json"]
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: trash.path))
        guard remaining.isSubset(of: names) else { throw Problem("Unexpected retirement contents") }

        var result = [(URL, FileIdentity)]()
        for name in names where remaining.contains(name) {
            let file = trash.appendingPathComponent(name)
            let identity = try FileIdentity(file, type: S_IFREG)
            if name == "rootfs.ext4", identity != expected.disk {
                throw Problem("Refusing to delete replacement disk")
            }
            result.append((file, identity))
        }
        return result
    }

    func verifyTrash() throws -> Bool { try Self.verifyContents(of: trash, expected: expected) != nil }

    consuming func purge(matching receipt: some RetirementManifest) throws -> RemovedDisk {
        guard receipt.id == id, receipt.storage == expected else { throw Problem("Foreign retirement") }
        if let files = try Self.verifyContents(of: trash, expected: expected) {
            var manifest = receipt.logs
            manifest["rootfs.ext4"] = expected.disk
            manifest["config.json"] = receipt.configuration
            guard files.allSatisfy({ manifest[$0.0.lastPathComponent] == $0.1 }) else {
                throw Problem("Retired file identity changed")
            }
            if !files.isEmpty { try receipt.verifyConfiguration(in: trash) }
            let disk = files.first { $0.0.lastPathComponent == "rootfs.ext4" }
            let lock = try disk.map { try $0.1.lockDisk(at: $0.0) }
            defer { try? lock?.close() }
            for (file, identity) in files {
                guard try FileIdentity(trash, type: S_IFDIR) == expected.directory,
                    try FileIdentity(file, type: S_IFREG) == identity, unlink(file.path) == 0
                else { throw Problem("Cannot retire \(file.lastPathComponent) for \(id)") }
            }
            guard try FileIdentity(trash, type: S_IFDIR) == expected.directory,
                rmdir(trash.path) == 0
            else { throw Problem("Cannot retire directory: \(id)") }
        }
        return try confirmAbsence()
    }

    consuming func confirmAbsence() throws -> RemovedDisk {
        let root = trash.deletingLastPathComponent()
        guard try Self.isDirectory(root), try !Self.isDirectory(trash),
            try !Self.isDirectory(root.appendingPathComponent(".creating-\(id)")),
            try !Self.isDirectory(root.appendingPathComponent(id.description))
        else { throw Problem("Storage reappeared during retirement: \(id)") }
        return RemovedDisk(id: id, storage: expected)
    }

    private static func isDirectory(_ path: URL) throws -> Bool {
        var info = stat()
        if lstat(path.path, &info) != 0, errno == ENOENT { return false }
        _ = try FileIdentity(path, type: S_IFDIR)
        return true
    }
}


struct RemovedDisk: ~Copyable {
    let id: ContainerID
    let storage: StorageIdentity
    fileprivate init(id: ContainerID, storage: StorageIdentity) {
        self.id = id
        self.storage = storage
    }
}
