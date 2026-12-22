import Domain
import Foundation

struct Record: Codable, Equatable {
    let version: Int
    let project: String
    let service: String
    let boot: BootConfig
    var manuallyStopped: Bool
}


/// A removal stays discoverable even if the process dies after unlinking
/// config.json. The identity check prevents a retry deleting a replacement.
private struct Removal: Codable {
    let record: Record
    let device: dev_t
    let inode: ino_t

    func matches(_ info: stat) -> Bool {
        device == info.st_dev && inode == info.st_ino
    }
}


enum Storage {
    case absent
    case stored(Record)
    case deleting(Record)

    var record: Record? {
        switch self {
        case .absent: nil
        case .stored(let record), .deleting(let record): record
        }
    }
}


public struct ContainerFiles: Sendable {
    public let project: String
    public let service: String
    let directory: URL
    private let parent: URL

    private static let removalPrefix = ".deleting."
    private var receipt: URL { parent.appendingPathComponent(Self.removalPrefix + service) }
    private var fm: FileManager { .default }

    public init(home: URL, project: String, service: String) throws {
        for value in [project, service] {
            guard value.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil else {
                throw Problem("Invalid project or service name: \(value)")
            }
        }

        self.project = project
        self.service = service

        parent = home.appendingPathComponent("projects/\(project)/containers")
        directory = parent.appendingPathComponent(service)
    }


    public static func existing(in home: URL) throws -> [Self] {
        let projects = home.appendingPathComponent("projects")
        guard try isDirectory(projects) else { return [] }

        var result = [Self]()
        for project in try FileManager.default.contentsOfDirectory(atPath: projects.path).sorted()
        where !project.hasPrefix(".") {
            guard try isDirectory(projects.appendingPathComponent(project)) else { continue }

            let parent = projects.appendingPathComponent(project + "/containers")
            guard try isDirectory(parent) else { continue }

            let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            let services = names.compactMap { name -> String? in
                if name.hasPrefix(removalPrefix) { return String(name.dropFirst(removalPrefix.count)) }
                return name.hasPrefix(".") ? nil : name
            }

            for name in Set(services).sorted() {
                result.append(try Self(home: home, project: project, service: name))
            }
        }

        return result
    }


    // lstat rejects aliases even when a link points to a nonexistent target.
    private static func isDirectory(_ url: URL) throws -> Bool {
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

    private func checkAncestors() throws {
        let project = parent.deletingLastPathComponent()
        for path in [project.deletingLastPathComponent(), project, parent] {
            guard try Self.isDirectory(path) else { return }
        }
    }

    public func savedImage() throws -> String? { try inspect().record?.boot.spec.image }

    private func checkFile(_ path: URL) throws {
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1
        else {
            throw Problem("Invalid container file: \(service)/\(path.lastPathComponent)")
        }
    }

    private func validate(_ record: Record) throws {
        guard (1...2).contains(record.version), record.project == project, record.service == service else {
            throw Problem("Unrecognized format or owner: \(service)")
        }
    }


    private func removal() throws -> Removal? {
        var info = stat()
        if lstat(receipt.path, &info) != 0 && errno == ENOENT { return nil }

        try checkFile(receipt)
        let pending = try JSONDecoder().decode(Removal.self, from: Data(contentsOf: receipt))
        try validate(pending.record)
        return pending
    }

    func inspect() throws -> Storage {
        try checkAncestors()
        if let pending = try removal() { return .deleting(pending.record) }
        guard try Self.isDirectory(directory) else { return .absent }

        let url = directory.appendingPathComponent("config.json")
        try checkFile(url)
        try checkFile(directory.appendingPathComponent("rootfs.ext4"))

        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
        try validate(record)
        return .stored(record)
    }

    func load() throws -> Record? {
        let storage = try inspect()
        if case .deleting = storage { throw Problem("Removal of \(service) is unfinished. Retry down.") }
        return storage.record
    }

    private func write(_ record: Record, in folder: URL) throws {
        let file = folder.appendingPathComponent("config.json")
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
    }


    func openLogs() throws -> (FileHandle, FileHandle) {
        func handle(_ name: String) throws -> FileHandle {
            let fd = open(
                directory.appendingPathComponent(name).path,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )

            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                if fd >= 0 { close(fd) }
                throw Problem("Cannot read log for \(service)")
            }

            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        return try (handle("stdout.log"), handle("stderr.log"))
    }


    func prepare(_ boot: BootConfig, runtime: any Runtime) async throws -> Record {
        guard case .absent = try inspect() else { throw Problem("Storage already exists: \(service)") }

        try fm.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let stage = parent.appendingPathComponent(".creating-\(UUID())")
        try fm.createDirectory(
            at: stage,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stage) }

        let record = Record(
            version: boot.spec.ports.isEmpty && boot.spec.mounts.isEmpty ? 1 : 2,
            project: project,
            service: service,
            boot: boot,
            manuallyStopped: false
        )
        try await runtime.unpack(boot, to: stage.appendingPathComponent("rootfs.ext4"))
        try write(record, in: stage)

        try fm.moveItem(at: stage, to: directory)
        return record
    }

    func setManualStop(_ stopped: Bool, for record: Record) throws -> Record {
        guard record.manuallyStopped != stopped else { return record }
        guard try load() == record else { throw Problem("Configuration changed outside the daemon") }

        var next = record
        next.manuallyStopped = stopped

        try write(next, in: directory)
        return next
    }


    func remove(_ record: Record) throws {
        try checkAncestors()

        let pending: Removal
        if let existing = try removal() {
            guard existing.record == record else { throw Problem("Removal owner changed: \(service)") }
            pending = existing
        } else {
            guard try load() == record else { throw Problem("Refusing to delete unrecognized storage") }

            var info = stat()
            guard lstat(directory.path, &info) == 0 else { throw Problem("Missing storage: \(service)") }
            pending = Removal(record: record, device: info.st_dev, inode: info.st_ino)
            try JSONEncoder().encode(pending).write(to: receipt, options: .atomic)
        }

        if try Self.isDirectory(directory) {
            var info = stat()
            guard lstat(directory.path, &info) == 0, pending.matches(info) else {
                throw Problem("Refusing to remove replacement storage: \(service)")
            }
            try fm.removeItem(at: directory)
        }

        try fm.removeItem(at: receipt)
    }
}
