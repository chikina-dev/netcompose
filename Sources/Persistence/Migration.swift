import CryptoKit
import Domain
import Foundation
import SpecRules

private struct LegacyConfig: Decodable, Equatable {
    let version: Int
    let project: String
    let service: String
    let boot: BootConfig
    var manuallyStopped: Bool
    var pendingCreation: Bool?
}

private struct LegacyRemoval: Decodable {
    let record: LegacyConfig
    let disk: FileIdentity?
    let device: dev_t
    let inode: ino_t
}

private struct FileSnapshot: Codable, Equatable {
    let identity: FileIdentity
    let size: off_t
    let seconds: Int
    let nanos: Int

    init(_ url: URL) throws {
        identity = try FileIdentity(url, type: S_IFREG)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw Problem("Missing \(url.lastPathComponent)") }
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }
}

private struct VerifiedFile: Codable, Equatable {
    let snapshot: FileSnapshot
    let digest: Data

    init(_ file: URL) throws {
        snapshot = try FileSnapshot(file)
        digest = try Self.digest(of: file)
        guard try FileSnapshot(file) == snapshot else {
            throw Problem("Migration copy changed during verification")
        }
    }

    private static func digest(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            hash.update(data: bytes)
        }
        return Data(hash.finalize())
    }
}


private struct MigrationPlan: Codable, Equatable {
    var directories = [String: FileIdentity]()
    var copies = [String: VerifiedFile]()
    var metadata = ProjectMetadata()
    var services = [String: ContainerID]()
    var originals = [String: VerifiedFile]()
    var switched = false
    var attempts: RecoveryAttempts?
    var reservations: NetworkReservations?
    var verified = [String: Intent]()
}


protocol MigrationTransfers {
    func copyItem(at source: URL, to target: URL) throws
    func moveItem(at source: URL, to target: URL) throws
    func removeItem(at url: URL) throws
}

extension MigrationTransfers {
    func copyItem(at source: URL, to target: URL) throws {
        try FileManager.default.copyItem(at: source, to: target)
    }

    func moveItem(at source: URL, to target: URL) throws {
        try FileManager.default.moveItem(at: source, to: target)
    }
}

private struct LocalTransfers: MigrationTransfers {
    func removeItem(at url: URL) throws {
        guard unlink(url.path) == 0 else {
            throw Problem("Cannot remove legacy file: \(url.lastPathComponent)")
        }
    }
}


/// A project is switched in one transaction. Before the switch, neither
/// the index nor cleanup can expose a partially copied container.
struct Migration {
    private static let serviceFiles = ["config.json", "rootfs.ext4", "stdout.log", "stderr.log"]
    private let files: ContainerFiles
    private let manager = FileManager.default
    private let transfers: any MigrationTransfers
    private var folder: URL { files.parent.deletingLastPathComponent() }
    private var key: Key<MigrationPlan> { Key("migration", files.project) }

    init(home: URL, project: String) throws {
        try self.init(home: home, project: project, transfers: LocalTransfers())
    }

    init(home: URL, project: String, transfers: any MigrationTransfers) throws {
        self.transfers = transfers
        files = try ContainerFiles(home: home, project: project, service: "recovery")
    }

    /// A legacy disk may still be locked when the daemon exits. Pin its
    /// source using the normal migration checkpoint, without starting a copy.
    struct ShutdownSources {
        private let pending: [String: MigrationPlan]
        private let unknown: Set<String>

        init(in home: URL) throws {
            var plans = [String: MigrationPlan]()
            var unreadable = Set<String>()
            for name in try StartupCleanup.legacyProjects(in: home) {
                do {
                    let migration = try Migration(home: home, project: name)
                    if let plan = try migration.unpublishedSource() { plans[name] = plan }
                } catch {
                    unreadable.insert(name)
                }
            }
            pending = plans
            unknown = unreadable
        }

        func pin(in rows: Records) throws -> Set<String> {
            for (name, plan) in pending {
                let key = Key<MigrationPlan>("migration", name)
                guard try rows.get(Key<ProjectMetadata>("projects", name)) == nil else { continue }
                if try rows.get(key) == nil {
                    try rows.replace(key, matching: nil, with: plan)
                }
            }
            return try Set(rows.keys("migration")).union(unknown)
        }

        func identity(of name: String, in rows: Records) throws -> ProjectID? {
            try rows.get(Key<MigrationPlan>("migration", name))?.metadata.id
        }
    }

    // A stop can be accepted after the switch while the old disk is still
    // awaiting cleanup. Advance only the matching intent in the stop transaction.
    static func recordStop(
        project: String,
        service: String,
        prior: Intent,
        stopped: Intent,
        in rows: Records
    ) throws {
        let key = Key<MigrationPlan>("migration", project)
        guard case .available(let plan) = try rows.inspect(key), plan.switched,
            plan.verified[service] == prior,
            plan.services[service] == prior.id, stopped.id == prior.id, stopped.manuallyStopped,
            stopped.storage == prior.storage, stopped.configurationDigest == prior.configurationDigest,
            stopped.head?.operation != nil, stopped.commandRevision > prior.commandRevision,
            try rows.get(Key<Intent>("containers/" + project, service)) == stopped
        else { return }
        var next = plan
        next.verified[service] = stopped
        try rows.replace(key, matching: plan, with: next)
    }

    /// A renamed copy before SQL publication still belongs to the original
    /// checkpoint. It cannot identify a sibling with the same service name.
    static func ownsMovedCopy(_ saved: Configuration, at folder: URL, in home: URL) throws -> Bool {
        try Database(home: home).read { rows in
            guard let plan = try rows.get(Key<MigrationPlan>("migration", saved.project)),
                !plan.switched, plan.metadata.id == saved.projectID,
                plan.services[saved.service] == saved.id,
                let expected = try rows.get(Key<FileIdentity>("migration-staging", saved.id.description))
            else { return false }
            return try FileIdentity(folder, type: S_IFDIR) == expected
        }
    }

    private func unpublishedSource() throws -> MigrationPlan? {
        try files.checkAncestors()
        let registered = try files.db.read { rows in
            try rows.get(files.projectKey) != nil || rows.get(key) != nil
        }
        guard !registered else { return nil }
        guard let plan = try scan(resuming: nil)?.plan else { return nil }
        try ContainerFiles.requireIndexedStorage(in: files.home, project: files.project)
        try files.db.read { try requireEmptyDestination($0) }
        return plan
    }


    func run(automatic: Bool = false) throws {
        try files.checkAncestors()
        let saved = try files.db.read { try $0.get(key) }
        if let saved, saved.switched {
            return try cleanup(saved, resuming: true, automatic: automatic)
        }
        guard try ContainerFiles.isDirectory(folder) else {
            if saved != nil { throw Problem("Missing legacy project during migration") }
            return
        }
        guard let source = try scan(resuming: saved) else { return }
        try ContainerFiles.requireIndexedStorage(in: files.home, project: files.project)

        var locks = [FileHandle]()
        defer { for lock in locks { try? lock.close() } }

        let removed = try verifyRemovals(source, locks: &locks)
        let configs = try readConfigs(source, excluding: removed, locks: &locks)
        let addresses = NetworkReservations(configs.mapValues { $0.boot.spec })
        try NetworkRules.validate(addresses)
        var checkpoint = source.plan
        if automatic {
            checkpoint.attempts = try (checkpoint.attempts ?? RecoveryAttempts()).reservingNext()
        }
        try files.db.update { rows in
            try requireEmptyDestination(rows)
            try rows.replace(key, matching: saved, with: checkpoint)
        }

        let staged = try stage(configs, from: checkpoint, locks: &locks)
        try ContainerFiles.requireIndexedStorage(in: files.home, project: files.project)
        let completed = try publish(
            staged,
            replacing: checkpoint,
            addresses: addresses,
            originals: configs
        )
        try cleanup(completed, resuming: false, automatic: false)
    }


    private struct Source {
        let plan: MigrationPlan
        let receipts: [String]
    }

    private func scan(resuming saved: MigrationPlan?) throws -> Source? {
        var plan = saved ?? MigrationPlan()
        guard !plan.switched, plan.verified.isEmpty, plan.copies.isEmpty,
            Set(plan.services.keys) == Set(plan.directories.keys),
            Set(plan.services.values).count == plan.services.count
        else { throw Problem("Inconsistent migration checkpoint") }
        plan.originals.removeAll()
        plan.directories.removeAll()
        let names =
            try ContainerFiles.isDirectory(files.parent)
            ? manager.contentsOfDirectory(atPath: files.parent.path) : []

        for name in names where !name.hasPrefix(".") {
            _ = try ContainerFiles(home: files.home, project: files.project, service: name)
            let source = files.parent.appendingPathComponent(name)
            guard try ContainerFiles.isDirectory(source) else { throw Problem("Invalid legacy storage") }
            let leaves = try manager.contentsOfDirectory(atPath: source.path)
            guard leaves.contains("config.json") || leaves.contains("rootfs.ext4") else { continue }
            plan.directories[name] = try FileIdentity(source, type: S_IFDIR)
            if plan.services[name] == nil { plan.services[name] = ContainerID() }
            for leaf in Self.serviceFiles {
                let path = "containers/\(name)/\(leaf)"
                let url = folder.appendingPathComponent(path)
                if leaves.contains(leaf) { plan.originals[path] = try VerifiedFile(url) }
            }
        }

        let receipts = names.filter { $0.hasPrefix(".deleting.") }
        for receipt in receipts {
            let path = "containers/" + receipt
            plan.originals[path] = try VerifiedFile(folder.appendingPathComponent(path))
        }

        guard !plan.originals.isEmpty || saved != nil else { return nil }
        guard try files.db.read({ try $0.get(files.projectKey) }) == nil else {
            throw Problem("Legacy files exist beside an active project")
        }
        if let saved,
            saved.originals != plan.originals || saved.directories != plan.directories
                || saved.services != plan.services
        {
            throw Problem("Legacy storage changed during migration")
        }

        return Source(plan: plan, receipts: receipts)
    }

    private func verifyRemovals(_ input: Source, locks: inout [FileHandle]) throws -> Set<String> {
        let plan = input.plan
        var removed = Set<String>()
        for receipt in input.receipts {
            let name = String(receipt.dropFirst(".deleting.".count))
            _ = try ContainerFiles(home: files.home, project: files.project, service: name)
            let data = try Data(contentsOf: files.parent.appendingPathComponent(receipt))
            let deletion = try JSONDecoder().decode(LegacyRemoval.self, from: data)
            try validate(deletion.record, name: name)
            if plan.services[name] != nil {
                let source = files.parent.appendingPathComponent(name)
                guard
                    try FileIdentity(source, type: S_IFDIR)
                        == FileIdentity(device: deletion.device, inode: deletion.inode),
                    plan.originals["containers/\(name)/rootfs.ext4"]?.snapshot.identity == deletion.disk
                        || !manager.fileExists(atPath: source.appendingPathComponent("rootfs.ext4").path)
                else { throw Problem("Legacy deletion owner changed") }
                if plan.originals["containers/\(name)/config.json"] != nil {
                    let config = try Data(contentsOf: source.appendingPathComponent("config.json"))
                    guard try JSONDecoder().decode(LegacyConfig.self, from: config) == deletion.record else {
                        throw Problem("Legacy deletion configuration changed")
                    }
                }
                if plan.originals["containers/\(name)/rootfs.ext4"] != nil {
                    locks.append(try lockDisk(source))
                }
            }
            removed.insert(name)
        }

        return removed
    }

    private func readConfigs(
        _ input: Source,
        excluding removed: Set<String>,
        locks: inout [FileHandle]
    ) throws -> [String: LegacyConfig] {
        let plan = input.plan
        var originals = [String: LegacyConfig]()
        for name in plan.services.keys where !removed.contains(name) {
            let source = files.parent.appendingPathComponent(name)
            _ = try StorageIdentity(in: source)
            locks.append(try lockDisk(source))
            let config = source.appendingPathComponent("config.json")
            try files.checkFile(config)
            let old = try JSONDecoder().decode(LegacyConfig.self, from: Data(contentsOf: config))
            try validate(old, name: name)
            originals[name] = old
        }

        return originals
    }


    private func stage(
        _ originals: [String: LegacyConfig],
        from checkpoint: MigrationPlan,
        locks: inout [FileHandle]
    ) throws -> MigrationPlan {
        var plan = checkpoint
        try manager.createDirectory(
            at: files.root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard try ContainerFiles.isDirectory(files.root) else { throw Problem("Invalid storage root") }

        var intents = [String: Intent]()
        for (name, old) in originals {
            guard let id = plan.services[name] else { throw Problem("Missing migration identity") }
            let source = files.parent.appendingPathComponent(name)
            let next = Configuration(
                project: old.project,
                projectID: plan.metadata.id,
                service: name,
                id: id,
                boot: old.boot
            )
            let target = try copy(next, source: source, plan: &plan, locks: &locks)
            intents[name] = Intent(
                id: id,
                storage: target,
                configurationDigest: try next.digest(),
                manuallyStopped: old.manuallyStopped,
                pendingCreation: old.pendingCreation
            )
            guard old.pendingCreation != true, !old.boot.spec.networks.isEmpty else { continue }
            plan.metadata.state.connections[name] = old.boot.spec.networks
            for link in old.boot.spec.networks where plan.metadata.state.networks[link.network.name] == nil {
                plan.metadata.state.networks[link.network.name] = NetworkID()
            }
        }

        plan.verified = intents
        return plan
    }

    private func publish(
        _ staged: MigrationPlan,
        replacing checkpoint: MigrationPlan,
        addresses: NetworkReservations,
        originals: [String: LegacyConfig]
    ) throws -> MigrationPlan {
        var plan = staged
        let intents = staged.verified
        for (path, original) in plan.originals {
            guard try FileSnapshot(folder.appendingPathComponent(path)) == original.snapshot else {
                throw Problem("Legacy file changed")
            }
        }
        plan.reservations = addresses
        plan.metadata.inventory = ProjectInventory(
            containers: intents.filter { $0.value.pendingCreation != true }.mapValues(\.id),
            reservations: addresses
        )
        plan.switched = true
        plan.attempts = nil
        try files.db.update { records in
            try requireEmptyDestination(records)
            try records.insertProject(plan.metadata, named: files.project)
            try records.put(files.projectKey, plan.metadata)
            for (name, intent) in intents {
                try records.registerContainer(intent.id, project: plan.metadata.id, service: name)
                try records.registerDisk(intent, project: plan.metadata.id, service: name)
                try records.replace(
                    Key<FileIdentity>("migration-staging", intent.id.description),
                    matching: intent.storage.directory,
                    with: nil
                )
                try records.put(Key<UUID>("migration-directory", intent.id.description), nil)
                if intent.pendingCreation != true {
                    try records.assign(intent.id, project: plan.metadata.id, service: name, reservation: nil)
                }
                try records.put(Key(files.index.namespace, name), intent)
            }
            let membership = try records.membership(of: plan.metadata, named: files.project)
            for (name, intent) in intents {
                guard let config = originals[name] else { throw Problem("Missing migration configuration") }
                try records.importDependencies(config.boot.spec.dependsOn, of: intent, in: membership)
            }
            try NetworkReservationStore(files).save(addresses, in: records)
            try records.replace(key, matching: checkpoint, with: plan)
            try records.verifyMigratedProject(plan.metadata, named: files.project)
        }
        return plan
    }

    private func requireEmptyDestination(_ rows: Records) throws {
        guard try rows.get(files.projectKey) == nil, try rows.keys(files.index.namespace).isEmpty,
            try rows.get(NetworkReservationStore(files).key) == nil, try rows.get(files.operation) == nil,
            try files.localOperations(in: rows).isEmpty, try rows.get(files.stops) == nil
        else { throw Problem("Migration would overwrite existing project data: \(files.project)") }
    }

    private func validate(_ config: LegacyConfig, name: String) throws {
        guard (1...2).contains(config.version), config.project == files.project, config.service == name else {
            throw Problem("Unrecognized legacy configuration for \(name)")
        }
    }

    private func lockDisk(_ source: URL) throws -> FileHandle {
        let disk = source.appendingPathComponent("rootfs.ext4")
        return try FileIdentity(disk, type: S_IFREG).lockDisk(at: disk)
    }

    private struct CopyStage {
        let path: URL
        let identity: FileIdentity
    }

    /// Rotate only the staging directory. The checkpoint, original identities,
    /// recovery budget and final container ID stay with the same migration.
    private func newStage(
        for target: ContainerID,
        replacing prior: FileIdentity?,
        named previous: UUID?
    ) throws -> CopyStage {
        let next = UUID()
        let path = files.root.appendingPathComponent(".migrating-\(next.uuidString)")
        try manager.createDirectory(
            at: path,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let identity = try FileIdentity(path, type: S_IFDIR)
        try files.db.update { rows in
            if let prior {
                let suffix = previous?.uuidString ?? target.description
                try rows.replace(Key<FileIdentity>("migration-preserved", suffix), matching: nil, with: prior)
            }
            try rows.replace(
                Key<FileIdentity>("migration-staging", target.description),
                matching: prior,
                with: identity
            )
            try rows.replace(
                Key<UUID>("migration-directory", target.description),
                matching: previous,
                with: next
            )
        }
        return CopyStage(path: path, identity: identity)
    }


    private func copy(
        _ config: Configuration,
        source: URL,
        plan: inout MigrationPlan,
        locks: inout [FileHandle]
    ) throws -> StorageIdentity {
        let target = files.root.appendingPathComponent(config.id.description)
        let names = ["rootfs.ext4", "stdout.log", "stderr.log"].filter {
            plan.originals["containers/\(config.service)/\($0)"] != nil
        }
        let directoryKey = Key<UUID>("migration-directory", config.id.description)
        let witness = Key<FileIdentity>("migration-staging", config.id.description)
        let (prior, priorDirectory) = try files.db.read { (try $0.get(witness), try $0.get(directoryKey)) }
        // An interrupted mkdir has no authority to delete the directory.
        // A fresh attempt gets its own path, with identity and name bound together.
        let suffix = priorDirectory?.uuidString ?? config.id.description
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try encoder.encode(config)
        var stage = files.root.appendingPathComponent(".migrating-\(suffix)")

        if try !ContainerFiles.isDirectory(target) {
            var directory: FileIdentity
            var existing = Set<String>()
            if let prior {
                guard try FileIdentity(stage, type: S_IFDIR) == prior else {
                    throw Problem("Migration staging directory changed")
                }
                directory = prior
                existing = Set(try manager.contentsOfDirectory(atPath: stage.path))
                guard existing.isSubset(of: names + ["config.json"]) else {
                    throw Problem("Unexpected migration contents")
                }
                // A crash while writing the generated config can also leave
                // a prefix. Keep the unverified directory and its witness intact.
                if existing.contains("config.json") {
                    let url = stage.appendingPathComponent("config.json")
                    try files.checkFile(url)
                    let bytes = try Data(contentsOf: url)
                    if bytes.count < payload.count, payload.starts(with: bytes) {
                        let key = "containers/\(config.service)/config.json"
                        guard let original = plan.originals[key],
                            try VerifiedFile(source.appendingPathComponent("config.json")) == original,
                            try FileIdentity(stage, type: S_IFDIR) == prior
                        else { throw Problem("Migration configuration source changed") }
                        let fresh = try newStage(for: config.id, replacing: prior, named: priorDirectory)
                        stage = fresh.path
                        directory = fresh.identity
                        existing.removeAll()
                    }
                }
                for name in names where existing.contains(name) {
                    let copy = try VerifiedFile(stage.appendingPathComponent(name))
                    let key = "containers/\(config.service)/\(name)"
                    guard let original = plan.originals[key] else {
                        throw Problem("Unknown migration source")
                    }
                    if copy.digest == original.digest { continue }

                    // A short write leaves an untrusted prefix. Never append to,
                    // overwrite or remove it, even if the directory still matches.
                    guard copy.snapshot.size < original.snapshot.size,
                        try VerifiedFile(source.appendingPathComponent(name)) == original,
                        try FileIdentity(stage, type: S_IFDIR) == prior
                    else { throw Problem("Interrupted migration copy changed: \(name)") }
                    let fresh = try newStage(for: config.id, replacing: prior, named: priorDirectory)
                    stage = fresh.path
                    directory = fresh.identity
                    existing.removeAll()
                    break
                }
            } else {
                let fresh = try newStage(for: config.id, replacing: nil, named: priorDirectory)
                stage = fresh.path
                directory = fresh.identity
            }

            for name in names where !existing.contains(name) {
                try transfers.copyItem(
                    at: source.appendingPathComponent(name),
                    to: stage.appendingPathComponent(name)
                )
            }
            let url = stage.appendingPathComponent("config.json")
            if existing.contains("config.json") {
                try files.checkFile(url)
                guard try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url)) == config
                else {
                    throw Problem("Staged configuration changed")
                }
            } else {
                try payload.write(to: url, options: .withoutOverwriting)
            }
            guard try FileIdentity(stage, type: S_IFDIR) == directory else {
                throw Problem("Migration directory changed before publication")
            }
            try transfers.moveItem(at: stage, to: target)
            guard try FileIdentity(target, type: S_IFDIR) == directory,
                try !ContainerFiles.isDirectory(stage)
            else { throw Problem("Migration destination changed during move") }
        } else {
            guard let prior, try FileIdentity(target, type: S_IFDIR) == prior,
                try !ContainerFiles.isDirectory(stage)
            else { throw Problem("Conflicting migration paths") }
        }
        guard try Set(manager.contentsOfDirectory(atPath: target.path)) == Set(names + ["config.json"])
        else { throw Problem("Unexpected migration destination contents") }
        locks.append(try lockDisk(target))
        let saved = target.appendingPathComponent("config.json")
        try files.checkFile(saved)
        guard try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: saved)) == config else {
            throw Problem("Migrated configuration mismatch")
        }
        let prefix = "containers/\(config.service)/"
        plan.copies[prefix + "config.json"] = try VerifiedFile(saved)
        for name in names {
            let proof = try VerifiedFile(target.appendingPathComponent(name))
            guard plan.originals[prefix + name]?.digest == proof.digest else {
                throw Problem("Migrated \(name) mismatch")
            }
            plan.copies[prefix + name] = proof
        }
        return try StorageIdentity(in: target)
    }

    private func valid(_ path: String, plan: MigrationPlan) -> Bool {
        let parts = path.components(separatedBy: "/")
        guard parts.first == "containers" else { return false }
        if parts.count == 2 { return parts[1].wholeMatch(of: /\.deleting\.[a-z0-9][a-z0-9._-]{0,62}/) != nil }
        guard parts.count == 3, plan.services[parts[1]] != nil,
            parts[1].wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil
        else { return false }
        return Self.serviceFiles.contains(parts[2])
    }

    private func verifyPublication(_ plan: MigrationPlan, in rows: Records) throws {
        let store = NetworkReservationStore(files)
        let committed = plan.verified.filter { $0.value.pendingCreation != true }.mapValues(\.id)
        guard plan.switched, try rows.get(key) == plan,
            try rows.get(files.projectKey) == plan.metadata,
            let expected = plan.reservations,
            plan.metadata.inventory == ProjectInventory(containers: committed, reservations: expected),
            try rows.get(store.key) == (expected.isEmpty ? nil : expected),
            try Set(rows.keys(files.index.namespace)) == Set(plan.verified.keys),
            Set(plan.directories.keys) == Set(plan.services.keys),
            Set(plan.verified.keys).isSubset(of: plan.services.keys)
        else { throw Problem("Unverified migration target or reservations: \(files.project)") }

        let membership = try rows.membership(of: plan.metadata, named: files.project)
        guard membership == ProjectMembership(id: plan.metadata.id, assigned: committed),
            Set(plan.services.values).count == plan.services.count
        else { throw Problem("Migration assignments changed") }

        var expectedCopies = Set<String>()
        for (name, id) in plan.services {
            _ = try ContainerFiles(home: files.home, project: files.project, service: name)
            if let intent = plan.verified[name] {
                guard id == intent.id, try rows.get(Key<Intent>(files.index.namespace, name)) == intent,
                    plan.originals["containers/\(name)/config.json"] != nil,
                    plan.originals["containers/\(name)/rootfs.ext4"] != nil
                else { throw Problem("Migration target replaced: \(name)") }
                try rows.checkDisk(intent, project: plan.metadata.id, service: name)
                guard
                    try rows.select(
                        "SELECT container_id FROM records WHERE namespace=? AND key=?",
                        [files.index.namespace, name]
                    ) == [[id.description]]
                else { throw Problem("Migration binding changed: \(name)") }

                let prefix = "containers/\(name)/"
                for path in plan.originals.keys where path.hasPrefix(prefix) {
                    expectedCopies.insert(path)
                    if path != prefix + "config.json",
                        plan.copies[path]?.digest != plan.originals[path]?.digest
                    {
                        throw Problem("Migration copy does not match source: \(path)")
                    }
                }
            } else if plan.originals["containers/.deleting.\(name)"] == nil {
                throw Problem("Missing legacy deletion receipt for \(name)")
            }
        }
        guard Set(plan.copies.keys) == expectedCopies else { throw Problem("Incomplete migration copies") }
    }


    private struct Destination {
        let directory: FileIdentity
        let snapshot: FileSnapshot

        func recheck(_ url: URL) throws {
            guard try FileIdentity(url.deletingLastPathComponent(), type: S_IFDIR) == directory,
                try FileSnapshot(url) == snapshot
            else {
                throw Problem("Migration destination changed: \(url.lastPathComponent)")
            }
        }
    }

    private struct Cleanup: ~Copyable {
        struct File {
            let source: URL
            let original: FileSnapshot
            let copy: URL?
        }
        let sources: [File]
        let directories: [(URL, FileIdentity)]
        let destinations: [URL: Destination]

        func checkDestinations() throws {
            for (url, proof) in destinations { try proof.recheck(url) }
        }
    }

    /// An interrupted cleanup can leave a subset of the original names.
    /// New inputs must never be silently accepted into the published project.
    private func checkSourceNames(allowed: Set<String>) throws {
        try files.checkAncestors()
        var found = Set<String>()
        if try ContainerFiles.isDirectory(files.parent) {
            for name in try manager.contentsOfDirectory(atPath: files.parent.path) {
                let path = "containers/" + name
                if name.hasPrefix(".deleting.") {
                    found.insert(path)
                } else if !name.hasPrefix(".") {
                    let directory = files.parent.appendingPathComponent(name)
                    guard try ContainerFiles.isDirectory(directory) else {
                        throw Problem("Invalid legacy storage")
                    }
                    let entries = try manager.contentsOfDirectory(atPath: directory.path)
                    // A neighbor with only logs is outside the source inventory.
                    // Still verify every remaining leaf of a participating service.
                    guard
                        entries.contains("config.json") || entries.contains("rootfs.ext4")
                            || allowed.contains(where: { $0.hasPrefix(path + "/") })
                    else { continue }
                    for leaf in entries where Self.serviceFiles.contains(leaf) {
                        found.insert(path + "/" + leaf)
                    }
                }
            }
        }
        guard found.isSubset(of: allowed) else { throw Problem("Legacy inventory changed during migration") }
    }

    private func inspectSources(
        _ plan: MigrationPlan,
        destinations: [URL: Destination],
        resuming: Bool,
        locks: inout [FileHandle]
    ) throws -> Cleanup {
        try checkSourceNames(allowed: Set(plan.originals.keys))
        var directories = [(URL, FileIdentity)]()
        for (name, identity) in plan.directories {
            let directory = files.parent.appendingPathComponent(name)
            guard try ContainerFiles.isDirectory(directory) else {
                if resuming { continue }
                throw Problem("Missing legacy directory: \(name)")
            }
            guard try FileIdentity(directory, type: S_IFDIR) == identity else {
                throw Problem("Legacy directory was replaced: \(name)")
            }
            directories.append((directory, identity))
        }

        var sources = [Cleanup.File]()
        for (path, original) in plan.originals.sorted(by: { $0.key < $1.key }) {
            guard valid(path, plan: plan) else { throw Problem("Invalid migration path") }
            let source = folder.appendingPathComponent(path)
            var info = stat()
            if resuming, lstat(source.path, &info) != 0 && errno == ENOENT { continue }
            if resuming, source.lastPathComponent == "rootfs.ext4" {
                locks.append(try lockDisk(source.deletingLastPathComponent()))
            }
            guard try FileSnapshot(source) == original.snapshot else {
                throw Problem("Legacy file was replaced: \(path)")
            }
            if resuming, try VerifiedFile(source) != original {
                throw Problem("Legacy file changed: \(path)")
            }
            let parts = path.components(separatedBy: "/")
            var copy: URL?
            if parts.count == 3, let intent = plan.verified[parts[1]] {
                copy = files.root.appendingPathComponent(intent.id.description).appendingPathComponent(
                    parts[2]
                )
            }
            sources.append(.init(source: source, original: original.snapshot, copy: copy))
        }
        return Cleanup(sources: sources, directories: directories, destinations: destinations)
    }

    private func verifyCopies(
        _ plan: MigrationPlan,
        resuming: Bool,
        locks: inout [FileHandle]
    ) throws -> [URL: Destination] {
        var destinations = [URL: Destination]()
        for (name, intent) in plan.verified {
            let target = try ContainerFiles(home: files.home, project: files.project, service: name)
            let directory = files.root.appendingPathComponent(intent.id.description)
            guard try target.load()?.id == intent.id else {
                throw Problem("Migration target replaced: \(name)")
            }
            if resuming { locks.append(try lockDisk(directory)) }

            for leaf in Self.serviceFiles {
                let path = "containers/\(name)/\(leaf)"
                guard plan.originals[path] != nil else { continue }
                guard let proof = plan.copies[path] else { throw Problem("Missing migration proof: \(path)") }
                let copy = directory.appendingPathComponent(leaf)

                // A previous cleanup may already have unlinked the only source of this file.
                let snapshot: FileSnapshot
                if resuming {
                    let current = try VerifiedFile(copy)
                    guard current.digest == proof.digest, current.snapshot.identity == proof.snapshot.identity
                    else {
                        throw Problem("Migrated content changed: \(path)")
                    }
                    snapshot = current.snapshot
                } else {
                    snapshot = try FileSnapshot(copy)
                    guard snapshot == proof.snapshot else {
                        throw Problem("Migration copy changed during publication: \(path)")
                    }
                }
                destinations[copy] = Destination(directory: intent.storage.directory, snapshot: snapshot)
            }
        }
        return destinations
    }

    private func cleanup(_ plan: MigrationPlan, resuming: Bool, automatic: Bool) throws {
        try DiskExclusion.withLocks(Array(plan.services.values)) {
            try cleanVerifiedCopies(plan, resuming: resuming, automatic: automatic)
        }
    }

    private func cleanVerifiedCopies(_ plan: MigrationPlan, resuming: Bool, automatic: Bool) throws {
        try files.checkAncestors()
        guard try plan.verified.isEmpty || ContainerFiles.isDirectory(files.root) else {
            throw Problem("Missing migration destination")
        }
        try ContainerFiles.requireIndexedStorage(in: files.home, project: files.project)
        try files.db.read { try verifyPublication(plan, in: $0) }

        var locks = [FileHandle]()
        defer { for lock in locks { try? lock.close() } }
        let copies = try verifyCopies(plan, resuming: resuming, locks: &locks)
        let cleanup = try inspectSources(plan, destinations: copies, resuming: resuming, locks: &locks)

        var current = plan
        if automatic {
            current.attempts = try (plan.attempts ?? RecoveryAttempts()).reservingNext()
            try files.db.update { rows in
                try verifyPublication(plan, in: rows)
                try rows.replace(key, matching: plan, with: current)
            }
        }
        try files.db.read { try verifyPublication(current, in: $0) }
        try cleanup.checkDestinations()
        try checkSourceNames(allowed: Set(current.originals.keys))
        try remove(cleanup)
        try checkSourceNames(allowed: [])
        try cleanup.checkDestinations()

        try files.db.update { rows in
            try verifyPublication(current, in: rows)
            try rows.replace(key, matching: current, with: nil)
        }
    }

    private func remove(_ cleanup: borrowing Cleanup) throws {
        for file in cleanup.sources {
            let source = file.source
            guard try ContainerFiles.isDirectory(source.deletingLastPathComponent()),
                try FileSnapshot(source) == file.original
            else { throw Problem("Legacy file was replaced: \(source.lastPathComponent)") }
            if let copy = file.copy {
                guard let proof = cleanup.destinations[copy] else { throw Problem("Missing copy proof") }
                try proof.recheck(copy)
            }
            try transfers.removeItem(at: source)
        }
        for (directory, identity) in cleanup.directories {
            guard try FileIdentity(directory, type: S_IFDIR) == identity else {
                throw Problem("Legacy directory was replaced")
            }
            if rmdir(directory.path) != 0, errno != ENOTEMPTY {
                throw Problem("Cannot retire legacy directory: \(directory.lastPathComponent)")
            }
        }
    }
}
