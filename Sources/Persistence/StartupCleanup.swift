import Domain
import Foundation
import Lifecycle

/// Called only while holding the daemon's exclusive home lock, before opening stores.
enum StartupCleanup {
    typealias Projects = StartupProjects

    @discardableResult
    static func run(in home: URL) throws -> Projects {
        try remove(in: home, prefix: ".init-", suffix: ".ext4")
        let builder = home.appendingPathComponent("builder")
        try remove(in: builder, prefix: ".creating-", suffix: ".ext4")
        try remove(in: builder, prefix: ".working-", suffix: ".ext4")
        try remove(in: home.appendingPathComponent("images"), prefix: ".staging-", suffix: "")
        try removeIngestSessions(in: home)
        if try isDirectory(builder) { try removeIngestSessions(in: builder) }

        var names = Set(try ContainerFiles.projects(in: home))
        names.formUnion(try ContainerFiles.operationNames(in: home))
        // The exclusive home lock proves that no previous dispatcher or VM
        // survives. It cannot prove a non-send. Preserve the consumed reason
        // and its budget, and record absence separately for this cold scan.
        try Database(home: home).update { rows in
            _ = try rows.change(
                """
                UPDATE launch_deliveries SET absence_epoch=?
                WHERE state='reserved' AND absence_epoch IS NULL
                """,
                [UUID().uuidString]
            )
        }
        names.formUnion(try legacyProjects(in: home))
        var results = Projects()
        for name in names {
            guard name.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil else { continue }
            results[name] = Result { try classify(in: home, project: name, automatic: true) }
        }
        for (name, issue) in try ContainerFiles.discardAbandonedCreations(in: home) {
            results[name] = .failure(issue)
        }
        for (name, issue) in try ContainerFiles.unindexedStorage(in: home) {
            if case .failure = results[name] { continue }
            results[name] = .failure(issue)
        }
        return results
    }

    /// Both cold start and reopening a quarantined project need a current
    /// partition before touching any surviving VM attachment.
    static func classify(in home: URL, project: String, automatic: Bool) throws -> [ContainerFiles] {
        let files = try discover(in: home, project: project, automatic: automatic)
        if !files.isEmpty, let partition = try StoragePartition.inspect(in: home, project: project) {
            throw RestrictedProject.isolated(partition)
        }
        return files
    }

    static func discover(
        in home: URL,
        project name: String,
        automatic: Bool = false
    ) throws -> [ContainerFiles] {
        let anchor = try ContainerFiles(home: home, project: name, service: "recovery")
        try anchor.checkAncestors()
        let operations = try anchor.pendingOperations()
        try ContainerFiles.resumeCreations(in: home, project: name)
        // Old versions left no ownership witness for scratch directories.
        // An empty directory can be dropped, but no file in it is ours to unlink.
        if try isDirectory(anchor.parent) {
            for name in try FileManager.default.contentsOfDirectory(atPath: anchor.parent.path)
            where name.hasPrefix(".creating-") && UUID(uuidString: String(name.dropFirst(10))) != nil {
                let path = anchor.parent.appendingPathComponent(name)
                if try isDirectory(path) { _ = rmdir(path.path) }
            }
        }
        try Migration(home: home, project: name).run(automatic: automatic)
        var failures = [String: Error]()
        try anchor.resumeExitWrites { failures[$0] = $1 }
        let files = try ContainerFiles.existing(in: home, project: name)
        try resumeLogs(in: home, files: files, failures: &failures)
        try anchor.resumeDeferredStops { failures[$0] = $1 }
        let failed = Set(failures.keys)
        let shared = try !operations.isEmpty || anchor.pendingAbort() != nil || anchor.pendingRelease() != nil
        if shared {
            let blocked = try StoragePartition.exclusions(beforeDecision: anchor, failed: failed)
            if !blocked.isEmpty {
                guard operations.allSatisfy({ $0.permits(blocked) }) else {
                    throw Problem("Unverified recovery participant in \(name)")
                }
                throw RestrictedProject.awaitingDecision(files: files, blocked: blocked)
            }
        }
        if let error = failures.values.first {
            guard
                let partition = try StoragePartition.inspect(
                    in: home,
                    project: name,
                    excluding: failed
                )
            else { throw error }
            throw RestrictedProject.isolated(partition)
        }
        return files
    }

    /// Live recovery may only replay work on members still held in isolation.
    static func repair(in home: URL, project: String, services: Set<String>) throws -> Set<String> {
        let anchor = try ContainerFiles(home: home, project: project, service: "recovery")
        var failures = [String: Error]()
        try anchor.resumeExitWrites(selecting: services) { failures[$0] = $1 }
        let files = try ContainerFiles.existing(in: home, project: project).filter {
            services.contains($0.service)
        }
        try resumeLogs(in: home, files: files, failures: &failures)
        try anchor.resumeDeferredStops(selecting: services) { failures[$0] = $1 }
        return Set(failures.keys)
    }

    private static func resumeLogs(
        in home: URL,
        files: [ContainerFiles],
        failures: inout [String: Error]
    ) throws {
        guard try ContainerFiles.hasUnpublishedLogs(in: home) else { return }
        for file in files {
            do { try file.resumeLogRollback() } catch { failures[file.service] = error }
        }
    }

    private static func removeIngestSessions(in root: URL) throws {
        let images = root.appendingPathComponent("images")
        let content = images.appendingPathComponent("content")
        guard try isDirectory(images), try isDirectory(content) else { return }
        try remove(in: content.appendingPathComponent("ingest"), prefix: "", suffix: "")
    }

    static func legacyProjects(in home: URL) throws -> [String] {
        let projects = home.appendingPathComponent("projects")
        guard try ContainerFiles.isDirectory(projects) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: projects.path).filter { name in
            guard name.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil else { return false }
            let directory = projects.appendingPathComponent(name)
            return (try? isEmptyLegacyLayout(directory)) != true
        }
    }

    /// Preserve unrelated files without counting them as an unfinished transfer.
    /// An incomplete listing cannot establish that the transfer has finished.
    private static func isEmptyLegacyLayout(_ project: URL) throws -> Bool {
        guard try isDirectory(project) else { return false }
        let containers = project.appendingPathComponent("containers")
        guard try isDirectory(containers) else {
            return try !FileManager.default.contentsOfDirectory(atPath: project.path).contains("containers")
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: containers.path) {
            if name.hasPrefix(".deleting.") || name.hasPrefix(".creating-") { return false }
            if name.hasPrefix(".") { continue }
            let source = containers.appendingPathComponent(name)
            guard try isDirectory(source) else { return false }
            let leaves = try FileManager.default.contentsOfDirectory(atPath: source.path)
            if leaves.contains("config.json") || leaves.contains("rootfs.ext4") { return false }
        }
        return true
    }

    private static func isDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    private static func remove(in directory: URL, prefix: String, suffix: String) throws {
        let manager = FileManager.default
        guard try isDirectory(directory) else { return }

        for name in try manager.contentsOfDirectory(atPath: directory.path) {
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { continue }
            let id = name.dropFirst(prefix.count).dropLast(suffix.count)
            guard id.count == 36, UUID(uuidString: String(id)) != nil else { continue }
            let item = directory.appendingPathComponent(name)
            let expected: FileAttributeType = suffix.isEmpty ? .typeDirectory : .typeRegular
            guard try manager.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType == expected
            else { continue }

            try manager.removeItem(at: item)
        }
    }
}
