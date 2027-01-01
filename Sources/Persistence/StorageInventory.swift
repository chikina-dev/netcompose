import Domain
import Foundation
import Lifecycle

extension LocalStorage {
    func durableOwners() throws -> DurableOwners {
        try Database(home: home).read { rows in
            var inventory = DurableOwners()
            try inventory.readProjects(in: rows, home: home)
            try inventory.readTransactions(in: rows)
            try inventory.readContainers(in: rows, home: home)
            return inventory
        }
    }
}


/// Use both the relational witnesses and the independently keyed payloads.
/// A missing project or one unreadable row must not hide the other keys.
extension DurableOwners {
    fileprivate mutating func readProjects(in rows: Records, home: URL) throws {
        for row in try rows.select("SELECT name,id FROM projects") {
            guard let id = UUID(uuidString: row[1]) else {
                issues[row[0]] = Problem("Invalid project identity: \(row[1])")
                continue
            }
            projects[row[0], default: []].insert(ProjectID(id))
        }
        for name in try rows.keys("projects") {
            switch try rows.inspect(Key<ProjectMetadata>("projects", name)) {
            case .available(let metadata):
                if projects[name] != [metadata.id] {
                    issues[name] = Problem("Project ownership mismatch: \(name)")
                }
                projects[name, default: []].insert(metadata.id)
                do {
                    let reservations = try NetworkReservationStore(home: home, project: name)
                    _ = try reservations.verified(in: rows)
                } catch {
                    if issues[name] == nil { issues[name] = Problem(String(describing: error)) }
                }
            case .damaged(let failure): issues[name] = failure
            case .absent: break
            }
        }
    }

    fileprivate mutating func readTransactions(in rows: Records) throws {
        for row in try rows.select("SELECT record_key,id,project_id FROM operations") {
            let name = String(row[0].prefix { $0 != "/" })
            guard let id = UUID(uuidString: row[1]), let project = UUID(uuidString: row[2]) else {
                issues[name] = Problem("Unverified transaction: \(row[1])")
                continue
            }
            transactions[name, default: []].insert(TransactionID(id))
            if projects[name] != [ProjectID(project)] {
                issues[name] = Problem("Unverified owner for transaction \(id)")
            }
            projects[name, default: []].insert(ProjectID(project))
        }
        for key in try rows.keys("operations") {
            let name = String(key.prefix { $0 != "/" })
            switch try rows.inspect(Key<Operation>("operations", key)) {
            case .available(let operation):
                let id = operation.change.id
                if operation.change.project != name || transactions[name]?.contains(id) != true {
                    issues[name] = Problem("Unverified transaction: \(id)")
                }
                transactions[name, default: []].insert(id)
                if let owner = operation.change.desired?.id { projects[name, default: []].insert(owner) }
            case .damaged(let failure): issues[name] = failure
            case .absent: break
            }
        }
        for name in try rows.keys("aborts") {
            switch try rows.inspect(Key<TransactionID>("aborts", name)) {
            case .available(let id):
                transactions[name, default: []].insert(id)
                if projects[name] == nil,
                    try rows.select(
                        "SELECT 1 FROM network_windows WHERE project=? AND kind='abort' AND operation=? AND peer IS NOT NULL",
                        [name, id.description]
                    ).isEmpty
                {
                    issues[name] = Problem("Missing project for abort \(id)")
                }
            case .damaged(let failure): issues[name] = failure
            case .absent: break
            }
        }
    }

}


extension Records {
    /// Inventory and image deletion must discover the same owners, even
    /// when only the relational side of a container record survives.
    func containerReferences() throws -> [(owner: Owner, id: String)] {
        try select(
            """
            WITH owners(project_id,service,id) AS (
                SELECT project_id,service,id FROM containers
                UNION SELECT project_id,service,container_id FROM service_bindings
                UNION SELECT project_id,service,live_id FROM operation_participants WHERE live_id IS NOT NULL
                UNION SELECT project_id,service,container_id FROM launch_deliveries
                    WHERE state='reserved' AND absence_epoch IS NULL
            )
            SELECT coalesce(p.name,''),o.service,o.id FROM owners o LEFT JOIN projects p ON p.id=o.project_id
            UNION SELECT substr(namespace,12),key,coalesce(container_id,'')
                FROM records WHERE namespace LIKE 'containers/%'
            """
        ).map { (Owner(project: $0[0], service: $0[1]), $0[2]) }
    }
}

extension DurableOwners {
    fileprivate mutating func readContainers(in rows: Records, home: URL) throws {
        for (owner, id) in try rows.containerReferences() {
            guard !owner.project.isEmpty, let uuid = UUID(uuidString: id) else {
                issues["@container/" + id] = Problem("Unverified container: \(id)")
                continue
            }
            containers[owner, default: []].insert(ContainerID(uuid))
            if projects[owner.project] == nil {
                issues[owner.project] = Problem("Missing project for \(owner.service) \(id)")
            }
        }
        // A payload may still identify the old physical target even when
        // the reference column is corrupt or points at a replacement.
        let keys = try rows.select("SELECT namespace,key FROM records WHERE namespace LIKE 'containers/%'")
        for row in keys {
            let owner = Owner(project: String(row[0].dropFirst("containers/".count)), service: row[1])
            let key = Key<Intent>(row[0], row[1])
            switch try rows.inspect(key) {
            case .available(let intent):
                if containers[owner] != [intent.id] {
                    issues[owner.project] = Problem("Container ownership mismatch: \(owner.service)")
                }
                containers[owner, default: []].insert(intent.id)
                guard let identities = projects[owner.project], identities.count == 1,
                    let project = identities.first, issues[owner.project] == nil
                else { continue }

                do {
                    let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
                    try rows.checkDisk(intent, project: project, service: owner.service)
                    try files.verifyIndexedStorage(intent, projectID: project)
                } catch {
                    issues[owner.project] = Problem("\(owner.service) (\(intent.id)): \(error)")
                }
            case .damaged(let failure): issues[owner.project] = failure
            case .absent: break
            }
        }
    }
}

/// Ownership, payload and trash can each outlive either of the others.
/// Only a verified pair of records may become a cleanup request.
struct RetirementInventory {
    private(set) var verified = [DiskRetirement]()
    private(set) var damaged = [String: Problem]()
    private(set) var conflicts = [ContainerID: Problem]()

    var isEmpty: Bool { verified.isEmpty && damaged.isEmpty }

    private(set) var absent = Set<ContainerID>()
    private var moving = [String: StorageIdentity]()
    private var unindexed = Set<String>()

    static func trashNames(in root: URL) throws -> Set<String> {
        guard try ContainerFiles.isDirectory(root) else { return [] }
        let prefix = ".deleting-"
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        return Set(entries.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
    }

    static func read(in db: Database, root: URL) throws -> Self {
        let trash = try trashNames(in: root)
        var inventory = try db.read { try read(in: $0, trash: trash, home: db.home) }
        inventory.observe(in: root)
        return inventory
    }

    static func read(in rows: Records, trash: Set<String>, home: URL) throws -> Self {
        let owners = try rows.select("SELECT id FROM retirements").map { $0[0] }
        let details = try rows.keys(DiskRetirement.namespace)
        let names = Set(owners).union(details)
        var inventory = Self()
        for name in trash.subtracting(names) {
            if let identity = try rows.movingDisk(name, home: home) {
                inventory.moving[name] = identity
            } else {
                inventory.unindexed.insert(name)
            }
        }
        for name in names.sorted() {
            let key = Key<DiskRetirement>(DiskRetirement.namespace, name)
            switch try rows.inspect(key) {
            case .available(let item):
                if item.key.name == name, try rows.bindsReceipt(item), try rows.matchesReceipt(item) {
                    inventory.verified.append(item)
                } else {
                    inventory.damaged[name] = Problem("Conflicting retirement ownership: \(name)")
                }
            case .absent:
                inventory.damaged[name] = Problem("Missing retirement receipt: \(name)")
            case .damaged(let failure):
                inventory.damaged[name] = failure
            }
        }
        return inventory
    }

    mutating func observe(in root: URL) {
        // A directory can disappear between readdir and the SQL snapshot
        // when another owner finishes its purge. Only a filesystem-only
        // witness may be discharged by absence. A lone SQL row stays damaged.
        for name in unindexed {
            let trash = root.appendingPathComponent(".deleting-\(name)")
            if (try? ContainerFiles.isDirectory(trash)) != false {
                damaged[name] = Problem("Missing retirement receipt: \(name)")
            }
        }
        for (name, identity) in moving {
            let trash = root.appendingPathComponent(".deleting-\(name)")
            if (try? ContainerFiles.isDirectory(root.appendingPathComponent(name))) != false
                || (try? StorageIdentity(in: trash)) != identity
            {
                damaged[name] = Problem("Missing retirement receipt: \(name)")
            }
        }
        for item in verified {
            do {
                if try item.location(in: root) == .absent { absent.insert(item.id) }
            } catch {
                conflicts[item.id] = Problem("Retirement location unverified: \(error)")
            }
        }
    }
}


extension Records {
    /// A rename can precede the transaction that transfers responsibility
    /// to the retirement journal. This case still belongs to the old intent.
    fileprivate func movingDisk(_ name: String, home: URL) throws -> StorageIdentity? {
        let owners = try select(
            """
            SELECT p.name,c.service FROM containers c
            JOIN projects p ON p.id=c.project_id WHERE c.id=?
            """,
            [name]
        )
        guard let row = owners.first,
            case .available(let intent) = try inspect(Key<Intent>("containers/" + row[0], row[1]))
        else { return nil }
        guard intent.id.description == name, intent.deleting, intent.deletionID != nil else { return nil }
        guard
            let files = try? ContainerFiles(
                home: home,
                project: row[0],
                service: row[1]
            )
        else { return nil }
        guard (try? authorizeRemoval(intent, for: files)) != nil else { return nil }
        return intent.storage
    }
}


struct StorageInventory {
    private(set) var migrating = [String: FileIdentity]()
    private(set) var indexed = Set<ContainerID>()
    private(set) var registering = [ContainerID: StorageIdentity]()
    private(set) var staging = [String: StagedDisk]()
    private(set) var issues = [String: Problem]()

    static func read(in home: URL) throws -> Self {
        let root = home.appendingPathComponent("containers")
        let trash = try RetirementInventory.trashNames(in: root)
        var (snapshot, retirements) = try Database(home: home).read { records in
            var snapshot = StorageInventory()
            for name in try records.projectNames() {
                switch try records.inspect(Key<ProjectMetadata>("projects", name)) {
                case .available: break
                case .absent: snapshot.issues[name] = Problem("Missing project record for \(name)")
                case .damaged(let failure): snapshot.issues[name] = failure
                }
                let namespace = "containers/" + name
                for service in try records.keys(namespace) {
                    switch try records.inspect(Key<Intent>(namespace, service)) {
                    case .available(let intent):
                        snapshot.indexed.insert(intent.id)
                        if intent.pendingCreation == true && !intent.deleting {
                            snapshot.registering[intent.id] = intent.storage
                        }
                    case .damaged(let failure): snapshot.issues[name] = failure
                    case .absent: throw Problem("Container index changed within a read")
                    }
                }
            }
            for name in try records.keys("migration-staging") {
                guard
                    case .available(let witness) = try records.inspect(
                        Key<FileIdentity>("migration-staging", name)
                    ),
                    case .available(let directory) = try records.inspect(
                        Key<UUID>("migration-directory", name)
                    )
                else { continue }
                snapshot.migrating[directory.uuidString] = witness
            }
            for name in try records.keys("migration-preserved") {
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    snapshot.issues["@disk/" + name] = Problem("Unknown preserved migration: \(name)")
                    continue
                }
                let path = root.appendingPathComponent(".migrating-\(name)")
                if (try? ContainerFiles.isDirectory(path)) != false {
                    snapshot.issues["@disk/" + name] = Problem(
                        "Preserved interrupted migration copy: \(path.path)"
                    )
                }
            }
            for name in try records.keys(StagedDisk.namespace) {
                let key = Key<StagedDisk>(StagedDisk.namespace, name)
                guard case .available(let stage) = try records.inspect(key),
                    stage.key.name == name, stage.origin?.id == stage.id
                else {
                    snapshot.issues["@disk/" + name] = Problem("Unverified staging record: \(name)")
                    continue
                }
                snapshot.staging[name] = stage
            }
            // A registered disk still has an owner if its intent went missing
            // before publication. The directory scan alone cannot see it.
            let registrations = try records.select(
                """
                SELECT d.container_id, coalesce(p.name,''), coalesce(c.service,'') FROM disks d
                LEFT JOIN containers c ON c.id=d.container_id
                LEFT JOIN projects p ON p.id=c.project_id
                """
            )
            for row in registrations {
                let name = row[1].isEmpty ? "@disk/\(row[0])" : row[1]
                guard let uuid = UUID(uuidString: row[0]) else {
                    snapshot.issues[name] = Problem("Invalid disk ID for \(name)/\(row[2]): \(row[0])")
                    continue
                }
                let id = ContainerID(uuid)
                if !snapshot.indexed.contains(id) {
                    snapshot.issues[name] = Problem("Missing container record for \(name)/\(row[2]): \(id)")
                }
            }
            return (snapshot, try RetirementInventory.read(in: records, trash: trash, home: home))
        }
        retirements.observe(in: root)
        for item in retirements.verified where item.movePending == true {
            snapshot.indexed.insert(item.id)
        }
        for (id, issue) in retirements.conflicts {
            snapshot.issues["@disk/\(id)"] = issue
        }
        for (name, issue) in retirements.damaged {
            snapshot.issues["@disk/" + name] = issue
        }
        return snapshot
    }
}


extension ContainerFiles {
    /// The name index is authoritative only if every published disk has an owner.
    /// Never infer a new intent from config.json alone.
    static func unindexedStorage(in home: URL) throws -> [String: Problem] {
        let root = home.appendingPathComponent("containers")
        let inventory = try StorageInventory.read(in: home)
        let entries = try isDirectory(root) ? FileManager.default.contentsOfDirectory(atPath: root.path) : []
        let published = entries.compactMap { UUID(uuidString: $0).map { ContainerID($0) } }
        var issues = inventory.issues

        for entry in entries where entry.hasPrefix(".migrating-") {
            let name = String(entry.dropFirst(".migrating-".count))
            let key = "@disk/" + name
            guard issues[key] == nil else { continue }
            if let owner = inventory.migrating[name],
                (try? FileIdentity(root.appendingPathComponent(entry), type: S_IFDIR)) == owner
            {
                continue
            }
            issues[key] = Problem("Unverified migration directory: \(entry)")
        }

        // A valid in-progress preparation has its own directory witness.
        // An unknown scratch path is preserved and reported independently.
        let prefix = ".creating-"
        let staging = entries.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        for key in Set(staging).union(inventory.staging.keys) {
            let folder = root.appendingPathComponent(prefix + key)
            guard let uuid = UUID(uuidString: key), ContainerID(uuid).description == key else {
                issues["@disk/" + key] = Problem("Unrecognized staging directory: \(key)")
                continue
            }
            let id = ContainerID(uuid)
            if !published.contains(id), !entries.contains(".deleting-\(id)") {
                if let stage = inventory.staging[key], !inventory.indexed.contains(id),
                    (try? stage.matches(folder)) == true
                {
                    continue
                }
                if inventory.staging[key] == nil, let expected = inventory.registering[id],
                    (try? StorageIdentity(in: folder)) == expected
                {
                    continue
                }
            }
            issues["@disk/\(id)"] = Problem("Unverified staging directory: \(prefix)\(key)")
        }

        for id in published where !inventory.indexed.contains(id) {
            if issues["@disk/\(id)"] != nil { continue }
            let folder = root.appendingPathComponent(id.description)
            // Removal can retire a different project's directory during a live check.
            let url = folder.appendingPathComponent("config.json")
            do {
                guard try isDirectory(folder) else { continue }
                _ = try FileIdentity(url, type: S_IFREG)
                let saved = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
                guard saved.id == id else { throw Problem("Unknown disk owner") }
                _ = try Self(home: home, project: saved.project, service: saved.service)
                if try Migration.ownsMovedCopy(saved, at: folder, in: home) { continue }
                issues[saved.project] = Problem(
                    "Unindexed storage for \(saved.project)/\(saved.service) (\(id)). Restore metadata.db before continuing."
                )
            } catch {
                // A disk with no trusted name cannot be assigned to a project.
                issues["@disk/\(id)"] = Problem("Quarantined disk \(id): \(error)")
            }
        }
        return issues
    }

    static func requireIndexedStorage(in home: URL, project: String) throws {
        if let issue = try unindexedStorage(in: home)[project] { throw issue }
    }
}
