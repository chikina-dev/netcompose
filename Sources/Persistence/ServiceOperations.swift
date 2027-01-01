import Domain
import NetworkAPI

/// A project-wide change owns the declaration. Operations on existing
/// containers can share its revision if their physical targets do not overlap.
extension ContainerFiles {
    private func serviceKey(_ id: TransactionID) -> Key<Operation> {
        Key("operations", "\(project)/\(id)")
    }

    func operationKey(_ id: TransactionID, in rows: Records) throws -> Key<Operation> {
        let key = serviceKey(id)
        return try rows.get(key) == nil ? operation : key
    }

    func admissionKey(
        for change: NetworkChange,
        targets: [String: ContainerID]?,
        participants: Set<String>?,
        in rows: Records
    ) throws -> Key<Operation> {
        let verified = try pendingOperations(in: rows)
        let existing = verified.filter { $0.localTargets != nil }
        let global = verified.first { $0.localTargets == nil }
        guard let targets else {
            guard global == nil else { throw Problem("Project recovery pending") }
            if !existing.isEmpty {
                guard let participants, !participants.isEmpty, !change.retireProject,
                    existing.allSatisfy({ participants.isDisjoint(with: ($0.localTargets ?? [:]).keys) })
                else { throw Problem("Service recovery pending") }
            }
            return operation
        }
        guard global?.permits(Set(targets.keys)) != false else { throw Problem("Project recovery pending") }

        guard !targets.isEmpty, !change.needsNetwork, !change.retireProject,
            change.removing.isEmpty, change.project == project,
            try rows.get(serviceKey(change.id)) == nil
        else { throw Problem("Service operation requires a stable network declaration") }

        for (name, id) in targets {
            let current = try rows.get(Key<Intent>(index.namespace, name))
            guard current?.id == id, current?.deleting == false, current?.pendingCreation != true,
                !existing.contains(where: { $0.localTargets?[name] != nil })
            else { throw Problem("Service changed or recovery pending: \(name)") }
        }
        return serviceKey(change.id)
    }

    func localOperations(in rows: Records) throws -> [Operation] {
        var seen = Set<String>()
        return try rows.keys("operations").filter { $0.hasPrefix(project + "/") }.map { key in
            guard let op = try rows.get(Key<Operation>("operations", key)),
                op.change.project == project, serviceKey(op.change.id).name == key,
                let targets = op.localTargets, !targets.isEmpty, seen.isDisjoint(with: targets.keys),
                op.foreground == nil, op.deleting.isEmpty, !op.change.needsNetwork, !op.change.retireProject
            else { throw Problem("Invalid service transaction for \(project)") }
            for (name, id) in targets {
                guard try rows.get(Key<Intent>(index.namespace, name))?.id == id else {
                    throw Problem("Mismatched operation target: \(project)/\(name)")
                }
            }
            seen.formUnion(targets.keys)
            return op
        }
    }

    /// Operational readers must validate the complete ownership snapshot.
    /// Only schema import may read payloads before their SQL witnesses exist.
    func projectOperation(in rows: Records) throws -> Operation? {
        try pendingOperations(in: rows).first { $0.localTargets == nil }
    }

    /// A momentarily stopped or failed VM is not the terminal observation
    /// of a service while its original activation still owns the same UID.
    func hasUnsettledMember(_ target: ContainerID) throws -> Bool {
        try db.read { rows in
            try rows.select(
                """
                SELECT p.operation_id FROM operation_participants p
                JOIN operations o ON o.id=p.operation_id AND o.project_id=p.project_id
                JOIN projects project ON project.id=p.project_id
                WHERE project.name=? AND p.service=? AND p.container_id=?
                AND p.role IN ('member','create') AND o.committed=0
                """,
                [project, service, target.description]
            ).isEmpty == false
        }
    }

    func pendingOperations() throws -> [Operation] {
        try db.read { try pendingOperations(in: $0) }
    }

    func pendingOperations(in rows: Records) throws -> [Operation] {
        _ = try stopInventory(in: rows)
        let operations = try savedOperations(in: rows)
        let ids = try rows.select(
            "SELECT o.id FROM operations o JOIN projects p ON p.id=o.project_id WHERE p.name=?",
            [project]
        )
        guard Set(ids.map { $0[0] }) == Set(operations.map { $0.change.id.description }) else {
            throw Problem("Missing operation or ownership record for \(project)")
        }
        if !operations.isEmpty {
            guard let metadata = try rows.get(projectKey) else { throw Problem("Missing transaction owner") }
            try rows.checkProject(metadata, named: project)
            for op in operations {
                let key = try operationKey(op.change.id, in: rows)
                try rows.checkOperation(op, key: key.name, project: metadata.id)
            }
        }
        return operations
    }

    func savedOperations(in rows: Records) throws -> [Operation] {
        let local = try localOperations(in: rows)
        guard let global = try rows.get(operation) else { return local }
        guard global.change.project == project, global.localTargets == nil,
            local.allSatisfy({ global.permits(Set(($0.localTargets ?? [:]).keys)) })
        else {
            throw Problem("Mismatched operation for \(project)")
        }
        return [global] + local
    }
}
