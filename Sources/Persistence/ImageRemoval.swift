import Domain
import Foundation
import Lifecycle

extension LocalStorage {
    /// A creation transfers its reference to the disk without reacquiring
    /// the catalog. Choose the owner in one snapshot, before reading files.
    func savedImages() throws -> Set<String> {
        guard try ContainerFiles.unindexedStorage(in: home).isEmpty else {
            throw Problem("Kept images: disk ownership cannot be verified")
        }
        let inventory = try Database(home: home).read { rows in
            try ImageReferences(home: home, in: rows)
        }
        return try inventory.tags()
    }
}


private struct ImageReferences {
    private var candidates = Set<String>()
    private var disks = [(ContainerFiles, ContainerID)]()

    init(home: URL, in rows: Records) throws {
        let references = try Dictionary(grouping: rows.containerReferences(), by: { $0.owner.project })
        let projects = try rows.projectNames()
        guard Set(references.keys).isSubset(of: projects) else { throw Problem("Missing image owner") }

        for project in projects {
            let anchor = try ContainerFiles(home: home, project: project, service: "recovery")
            guard let membership = try anchor.membership(in: rows) else {
                throw Problem("Missing image owner for \(project)")
            }
            let operation = try anchor.projectOperation(in: rows)
            for (owner, id) in references[project] ?? [] {
                let file = try ContainerFiles(home: home, project: project, service: owner.service)
                let binding = membership[owner.service]
                guard binding.id?.description == id else {
                    throw Problem("Conflicting image references: \(owner)")
                }

                switch binding {
                case .assigned(let target):
                    guard try rows.get(file.index)?.id == target else {
                        throw Problem("Missing image reference: \(owner)")
                    }
                    disks.append((file, target))
                case .reserved(let transaction, let target):
                    guard let operation, operation.change.id == transaction else {
                        throw Problem("Missing creation for \(owner)")
                    }
                    candidates.insert(try operation.imageReference(for: file, target: target, in: rows))
                case .vacant:
                    throw Problem("Unassigned image reference: \(owner)")
                }
            }
        }
    }

    func tags() throws -> Set<String> {
        var result = candidates
        for (file, target) in disks {
            guard let record = try file.inspect().record, record.id == target else {
                throw Problem("Image owner changed: \(file.service)")
            }
            result.insert(record.boot.spec.image)
        }
        return result
    }
}

extension Operation {
    /// Between registration and rename, only the creation declaration can
    /// identify the tag. Require its exact disk and configuration witness.
    fileprivate func imageReference(
        for file: ContainerFiles,
        target: ContainerID,
        in rows: Records
    ) throws -> String {
        guard intent?.action == .up, let member = intent?.members[file.service], member.demand == .create,
            creating?[file.service] == target, let spec = member.boot?.spec ?? member.imageSource
        else { throw Problem("Missing image declaration: \(file.service)") }

        guard let disk = try rows.get(file.index) else { return spec.image }
        guard let owner = change.desired?.id, disk.id == target, disk.pendingCreation == true,
            let boot = member.boot
        else { throw Problem("Unverified image owner: \(file.service)") }

        try rows.checkDisk(disk, project: owner, service: file.service)
        let config = Configuration(
            project: file.project,
            projectID: owner,
            service: file.service,
            id: disk.id,
            boot: boot
        )
        guard try config.matches(disk.configurationDigest) else {
            throw Problem("Image configuration changed: \(file.service)")
        }
        return spec.image
    }
}


/// Only an explicit down --rmi consumes pending work. A new container with
/// the same service name replaces the previous removal request.
struct ImageRemoval {
    let targets: Set<ImageUse>
    let remaining: Set<ImageUse>

    init(pending: Set<ImageUse>, current: [ImageUse], selected: [String], mode: RemoveImages) {
        let scope = Set(selected)
        let live = Set(current.map(\.service))
        let prior = pending.filter { !live.contains($0.service) }
        let candidates = prior.union(current)

        targets = candidates.filter {
            (scope.isEmpty || scope.contains($0.service)) && (mode == .all || $0.generated)
        }
        remaining = prior.subtracting(targets)
    }

    var staged: Set<ImageUse> { targets.union(remaining) }
}


struct ImageRemovalJournal: ImageRemovals {
    private let anchor: ContainerFiles
    private let home: URL
    var key: Key<[ImageUse]> { Key(Self.namespace, anchor.project) }
    var database: Database { Database(home: home) }

    init(home: URL, project: String) throws {
        self.home = home
        anchor = try ContainerFiles(home: home, project: project, service: "recovery")
    }

    struct Intake {
        private let journal: ImageRemovalJournal

        static func observe(_ request: OperationRequest?, in home: URL) throws -> Self? {
            guard let request, request.action == .down else { return nil }
            return try Self(journal: ImageRemovalJournal(home: home, project: request.project))
        }

        func bind(
            _ request: OperationRequest,
            members: ProjectIntent?,
            in rows: Records
        ) throws -> OperationRequest {
            guard journal.anchor.project == request.project else { throw Problem("Foreign image journal") }
            return try journal.admit(request, members: members, in: rows)
        }
    }

    /// The old journal and the selected disk owners are read under the same
    /// SQLite transaction as the new request. Neither can advance alone.
    func admit(
        _ request: OperationRequest,
        members: ProjectIntent?,
        in rows: Records
    ) throws -> OperationRequest {
        guard request.action == .down else { return request }
        let current = try (members?.members ?? [:]).compactMap { name, member -> ImageUse? in
            guard member.demand == .remove, let target = member.prior, let boot = member.boot else {
                throw Problem("Missing image owner: \(name)")
            }
            guard
                request.targets[name] == target
                    || (request.targets[name] == .some(nil) && request.targets.keys.contains(name))
            else { throw Problem("Changed image owner: \(name)") }
            return ImageUse(project: request.project, service: name, boot: boot)
        }

        let previous: Set<ImageUse>
        do {
            previous = try verified(try rows.data(key))
        } catch let issue as Problem {
            if case .down = request.command { throw issue }
            // Plain down has no authority to consume a damaged removal.
            return request
        }

        let next: Set<ImageUse>
        let admitted: OperationRequest
        if case .down(let selected, let mode) = request.command {
            let plan = ImageRemoval(pending: previous, current: current, selected: selected, mode: mode)
            next = plan.staged
            admitted = request.withRemovalTargets(plan.targets)
        } else {
            let live = Dictionary(uniqueKeysWithValues: current.map { ($0.service, $0) })
            next = previous.filter { live[$0.service] == nil || live[$0.service] == $0 }
            admitted = request
        }
        if previous != next { try replace(next, expecting: previous, in: rows) }
        return admitted
    }

    func authorized(by admission: borrowing ImageRemovalAdmission) throws -> PendingImageRemoval {
        let request = admission.request
        guard request.project == anchor.project, case .down(let selected, let mode) = request.command,
            let approved = request.removalTargets
        else { throw Problem("Missing image removal admission") }
        let staged = try database.read { rows in
            try requireRetirement(request, in: rows)
            return try verified(rows.data(key))
        }
        let plan = ImageRemoval(pending: staged, current: [], selected: selected, mode: mode)
        guard approved == plan.targets.sorted(by: { $0.service < $1.service }) else {
            throw Problem("Changed image removal selection")
        }
        return PendingImageRemoval(targets: plan.targets) { confirmation in
            try database.update { rows in
                try requireRetirement(request, in: rows)
                try rows.confirmImageCleanup(confirmation)
                try replace(plan.remaining, expecting: staged, in: rows)
            }
        }
    }

    /// The request can be present before membership changes. A committed
    /// removal may still owe physical cleanup or a network acknowledgement.
    private func requireRetirement(_ request: OperationRequest, in rows: Records) throws {
        guard let admitted = try rows.activeRequest(request.id),
            admitted.removalIssuer == request.removalIssuer,
            admitted.removalTargets == request.removalTargets, admitted.targets == request.targets,
            admitted.project == anchor.project, admitted.action == .down
        else { throw Problem("Image removal request changed") }
        for name in request.targets.keys {
            let key = Key<Intent>(anchor.index.namespace, name)
            guard case .absent = try rows.inspect(key),
                try rows.select(
                    """
                    SELECT 1 FROM service_bindings b JOIN projects p ON p.id=b.project_id
                    WHERE p.name=? AND b.service=?
                    """,
                    [anchor.project, name]
                ).isEmpty
            else { throw Problem("Image owner has not retired: \(name)") }
        }
    }

    func read() throws -> Set<ImageUse> {
        return try database.read { try verified($0.data(key)) }
    }

    fileprivate func verified(_ bytes: Data?) throws -> Set<ImageUse> {
        guard let bytes else { return [] }
        guard let entries = try? JSONDecoder().decode([ImageUse].self, from: bytes) else {
            throw Problem("Invalid image removal record for \(anchor.project)")
        }
        var seen = Set<String>()
        for entry in entries {
            _ = try ContainerFiles(home: home, project: entry.project, service: entry.service)
            guard entry.project == anchor.project, seen.insert(entry.service).inserted else {
                throw Problem("Invalid image removal record for \(anchor.project)")
            }
        }
        return Set(entries)
    }

    func replace(_ entries: Set<ImageUse>, expecting prior: Set<ImageUse>, in rows: Records) throws {
        guard try verified(rows.data(key)) == prior else { throw Problem("Image removal record changed") }
        let ordered = entries.sorted { $0.service < $1.service }
        try rows.put(key, ordered.isEmpty ? nil : ordered)
    }
}

extension LocalStorage {
    func imageRemovalInventory() throws -> ImageRemovalInventory {
        try Database(home: home).read { rows in
            var inventory = ImageRemovalInventory()
            for project in try rows.keys(ImageRemovalJournal.namespace) {
                do {
                    let journal = try ImageRemovalJournal(home: home, project: project)
                    let entries = try journal.verified(rows.data(journal.key))
                    inventory.projects[project] = entries
                } catch {
                    inventory.issues[project] = Problem("Invalid image removal record: \(error)")
                }
            }
            return inventory
        }
    }
}

extension ImageRemovalJournal {
    fileprivate static let namespace = "image-removals"
}
