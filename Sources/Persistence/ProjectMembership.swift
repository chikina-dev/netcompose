import Domain
import Lifecycle

extension ContainerFiles {
    func projectIdentity() throws -> ProjectID? {
        try db.read { try projectMetadata(in: $0)?.id }
    }

    /// Buckets without their matching project row (and vice versa) are
    /// incomplete observations. They cannot authorize fresh declarations.
    func projectMetadata(in rows: Records) throws -> ProjectMetadata? {
        switch try rows.inspect(projectKey) {
        case .damaged(let error): throw error
        case .absent:
            guard try rows.select("SELECT id FROM projects WHERE name=?", [project]).isEmpty else {
                throw Problem("Missing project record for \(project)")
            }
            return nil
        case .available(let metadata):
            try rows.checkProject(metadata, named: project)
            return metadata
        }
    }

    func reserveNames(
        _ names: Set<String>,
        for transaction: TransactionID,
        project: ProjectMetadata,
        in rows: Records
    ) throws -> [String: ContainerID] {
        guard !names.isEmpty else { return [:] }
        guard !project.retiring else { throw Problem("Project retirement pending") }

        var membership = ProjectMembership(id: project.id, assigned: project.inventory?.containers ?? [:])
        var planned = [String: ContainerID]()
        for name in names.sorted() {
            let key = Key<Intent>(index.namespace, name)
            guard try rows.get(key) == nil else { throw Problem("Service already exists: \(name)") }
            let id = ContainerID()
            try membership.reserve(name, for: transaction, id: id)
            planned[name] = id
        }
        return planned
    }


    /// A single read transaction observes the same declaration and reservations.
    /// A damaged sibling index cannot change another service's admission identity.
    func membership() throws -> ProjectMembership? {
        try db.read { try membership(in: $0) }
    }

    func membership(in rows: Records) throws -> ProjectMembership? {
        guard let metadata = try projectMetadata(in: rows) else { return nil }
        let result = try rows.membership(of: metadata, named: project)
        for (name, slot) in result.services {
            if case .reserved(let tx, let id) = slot {
                guard let pending = try projectOperation(in: rows), pending.change.id == tx,
                    pending.change.desired?.id == metadata.id, !pending.committed,
                    pending.creating?[name] == id
                else { throw Problem("Service reservation lost its transaction") }
            }
        }
        return result
    }
}


extension Operation {
    func verifyReservations(_ records: [Record]) throws {
        var remaining = creating ?? [:]
        for record in records {
            guard let id = remaining.removeValue(forKey: record.service) else { continue }
            var slot = ServiceBinding.reserved(change.id, id)
            try slot.resolve(change.id, id: record.id, commit: true)
            guard record.pendingCreation == true else { throw Problem("Creation already resolved") }
        }
        guard remaining.isEmpty else { throw Problem("Unfinished service creation") }
    }
}
