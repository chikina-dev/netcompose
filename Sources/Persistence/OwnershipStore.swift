import Domain
import Foundation
import Lifecycle

extension FileIdentity {
    var storageKey: String { "\(device):\(inode)" }
}

extension Records {
    func projectNames() throws -> [String] {
        try select(
            "SELECT name FROM projects UNION SELECT key FROM records WHERE namespace='projects' ORDER BY 1"
        ).map { $0[0] }
    }

    func insertProject(_ metadata: ProjectMetadata, named name: String) throws {
        try change(
            "INSERT INTO projects(id,name,revision) VALUES(?,?,?)",
            [metadata.id.description, name, String(metadata.state.revision)]
        )
    }

    func checkProject(_ metadata: ProjectMetadata, named name: String) throws {
        let revision = try select(
            "SELECT revision FROM projects WHERE id=? AND name=?",
            [metadata.id.description, name]
        )
        guard revision == [[String(metadata.state.revision)]] else {
            throw Problem("Project identity or revision changed: \(name)")
        }
    }

    func advanceProject(_ metadata: ProjectMetadata, replacing revision: UInt64) throws {
        guard
            try change(
                "UPDATE projects SET revision=? WHERE id=? AND revision=?",
                [String(metadata.state.revision), metadata.id.description, String(revision)]
            ) == 1
        else { throw Problem("Stale declaration") }
    }

    func registerContainer(_ id: ContainerID, project: ProjectID, service: String) throws {
        guard try select("SELECT id FROM retirements WHERE id=?", [id.description]).isEmpty else {
            throw Problem("Container ID was retired")
        }
        try change(
            "INSERT INTO containers(id,project_id,service) VALUES(?,?,?)",
            [id.description, project.description, service]
        )
    }

    func registerDisk(_ intent: Intent, project: ProjectID, service: String) throws {
        let identity = intent.storage
        guard
            try change(
                """
                INSERT INTO disks(container_id,directory,disk,manual_stop)
                SELECT id,?,?,? FROM containers WHERE id=? AND project_id=? AND service=?
                AND NOT EXISTS (SELECT 1 FROM retirements WHERE directory=? OR disk=?)
                """,
                [
                    identity.directory.storageKey, identity.disk.storageKey,
                    intent.manuallyStopped ? "1" : "0", intent.id.description,
                    project.description, service, identity.directory.storageKey, identity.disk.storageKey,
                ]
            ) == 1
        else { throw Problem("Disk registration owner changed") }
    }

    /// The durable stop fence survives removal of the transient stop group.
    /// Generic payload writes cannot change it.
    func saveManualState(_ intent: Intent, at key: Key<Intent>) throws {
        guard
            try change(
                "UPDATE disks SET manual_stop=? WHERE container_id=?",
                [intent.manuallyStopped ? "1" : "0", intent.id.description]
            ) == 1
        else { throw Problem("Lost stop owner: \(intent.id)") }
        if intent.allocationAttempts == nil { try settleHostAttempts(intent) }
        try put(key, intent)
    }

    func checkDisk(_ intent: Intent, project: ProjectID, service: String) throws {
        let physical = try select(
            """
            SELECT directory,disk FROM disks JOIN containers ON id=container_id
            WHERE id=? AND project_id=? AND service=?
            """,
            [intent.id.description, project.description, service]
        )
        guard physical == [[intent.storage.directory.storageKey, intent.storage.disk.storageKey]] else {
            throw Problem("Disk identity changed: \(service)")
        }
    }

    func assign(_ id: ContainerID, project: ProjectID, service: String, reservation: TransactionID?) throws {
        let owner = [project.description, service, id.description]
        if let reservation {
            guard
                try change(
                    """
                    UPDATE service_bindings SET reservation=NULL
                    WHERE project_id=? AND service=? AND container_id=? AND reservation=?
                    """,
                    owner + [reservation.description]
                ) == 1
            else { throw Problem("Creation reservation changed: \(service)") }
        } else {
            try change(
                "INSERT INTO service_bindings(project_id,service,container_id) VALUES(?,?,?)",
                owner
            )
        }
    }

    func membership(of metadata: ProjectMetadata, named name: String) throws -> ProjectMembership {
        try checkProject(metadata, named: name)
        let rows = try select(
            """
            SELECT service,container_id,coalesce(reservation,'') FROM service_bindings
            WHERE project_id=? ORDER BY service
            """,
            [metadata.id.description]
        )
        var assigned = [String: ContainerID]()
        var reserved = [(String, TransactionID, ContainerID)]()
        for row in rows {
            guard let id = UUID(uuidString: row[1]) else { throw Problem("Invalid container identity") }
            if row[2].isEmpty {
                assigned[row[0]] = ContainerID(id)
            } else if let operation = UUID(uuidString: row[2]) {
                reserved.append((row[0], TransactionID(operation), ContainerID(id)))
            } else {
                throw Problem("Invalid reservation identity")
            }
        }
        if let inventory = metadata.inventory, inventory.containers != assigned {
            throw Problem("Project inventory disagrees with service bindings: \(name)")
        }
        var result = ProjectMembership(id: metadata.id, assigned: assigned)
        for (service, operation, id) in reserved {
            try result.reserve(service, for: operation, id: id)
        }
        return result
    }
}


extension Records {
    func registerOperation(_ op: Operation, key: String, project: ProjectID) throws {
        let tx = op.change.id.description
        let owner = project.description
        try change(
            "INSERT INTO operations(id,project_id,record_key,committed,foreground) VALUES(?,?,?,?,?)",
            [tx, owner, key, op.committed ? "1" : "0", op.foreground == nil ? "0" : "1"]
        )

        try importDecisionWindow(op)
        if !op.committed {
            for (name, id) in op.creating ?? [:] {
                if try select("SELECT id FROM containers WHERE id=?", [id.description]).isEmpty {
                    try registerContainer(id, project: project, service: name)
                }
                try change(
                    "INSERT INTO service_bindings(project_id,service,container_id,reservation) VALUES(?,?,?,?)",
                    [owner, name, id.description, tx]
                )
            }
        }

        let names = Set(op.participants ?? []).union(op.change.requests.keys.map(\.service))
            .union(op.creating?.keys.map { $0 } ?? []).union(op.deleting.keys)
            .union(op.localTargets?.keys.map { $0 } ?? [])
        for name in names {
            let member = try select(
                "SELECT container_id FROM service_bindings WHERE project_id=? AND service=?",
                [owner, name]
            ).first?.first
            let target = op.deleting[name] ?? op.creating?[name] ?? op.localTargets?[name]
            guard let id = target?.description ?? member else { continue }
            let retired = op.deleting[name] != nil && op.committed
            let role =
                op.deleting[name] != nil
                ? (retired ? "retired" : "delete")
                : (op.creating?[name] == nil ? "member" : "create")
            try change(
                """
                INSERT INTO operation_participants(operation_id,project_id,service,role,container_id,live_id)
                VALUES(?,?,?,?,?,NULLIF(?,''))
                """,
                [tx, owner, name, role, id, retired ? "" : id]
            )
        }
    }

    func checkOperation(_ op: Operation, key: String, project: ProjectID) throws {
        guard
            try select(
                "SELECT project_id,committed,foreground FROM operations WHERE id=? AND record_key=?",
                [op.change.id.description, key]
            ) == [[project.description, op.committed ? "1" : "0", op.foreground == nil ? "0" : "1"]]
        else {
            throw Problem("Transaction ownership changed")
        }
        guard op.change.desired?.id == project else { throw Problem("Operation project identity changed") }
        if op.intent == nil { try requireUntrackedOperation(op.change.id) }
        try checkRequestOrigin(op)
        try checkDecisionWindow(op)
        try checkParticipants(of: op)
        try checkPublicationIndex(op)
        if let targets = op.foreground {
            guard op.committed, op.localTargets == nil, op.deleting.isEmpty, !targets.isEmpty else {
                throw Problem("Invalid foreground decision")
            }
            try checkForeground(targets, operation: op.change.id, project: project)
        }
        let removals = try select(
            """
            SELECT service,container_id,role FROM operation_participants
            WHERE operation_id=? AND role IN ('delete','retired') ORDER BY service
            """,
            [op.change.id.description]
        )
        let expected = op.deleting.sorted { $0.key < $1.key }.map {
            [$0.key, $0.value.description, op.committed ? "retired" : "delete"]
        }
        guard removals == expected else { throw Problem("Removal participants changed") }
    }

    /// Only a verified participant set may prove two operations disjoint.
    /// A rolled-back creation can have transferred its disk before abort
    /// completion. No live owner can be inferred from its missing row.
    /// A missing payload cannot turn a registered or withdrawing candidate
    /// into an operation from before candidate tracking.
    private func requireUntrackedOperation(_ id: TransactionID) throws {
        let rows = try select(
            """
            SELECT 1 FROM operations o
            WHERE o.id=? AND o.withdrawing=0 AND o.resource_revision=0 AND o.network_status IS NULL
              AND NOT EXISTS (
                SELECT 1 FROM operation_participants p WHERE p.operation_id=o.id
                  AND (p.observed_revision<>0 OR p.resource_status IS NOT NULL)
              )
              AND NOT EXISTS (SELECT 1 FROM request_members m WHERE m.candidate=o.id)
            """,
            [id.description]
        )
        guard rows == [["1"]] else { throw Problem("Missing candidate intent") }
    }

    private func checkParticipants(of op: Operation) throws {
        let rows = try select(
            "SELECT service,role,container_id FROM operation_participants WHERE operation_id=?",
            [op.change.id.description]
        )
        let names = Set(rows.map { $0[0] })
        var required = op.participants ?? names
        if !op.committed {
            for (service, id) in op.creating ?? [:] where !names.contains(service) {
                guard try select("SELECT id FROM containers WHERE id=?", [id.description]).isEmpty else {
                    throw Problem("Missing creation participant")
                }
                required.remove(service)
            }
        }
        guard required == names, op.localTargets.map({ Set($0.keys) == names }) ?? true else {
            throw Problem("Transaction participants changed")
        }
        for row in rows {
            let name = row[0]
            if op.deleting[name] == nil, op.creating?[name] == nil, row[1] != "member" {
                throw Problem("Unexpected participant role: \(name)")
            }
            if let target = op.localTargets?[row[0]] {
                guard row[1] == "member", row[2] == target.description else {
                    throw Problem("Service transaction participants changed")
                }
            }
            if let created = op.creating?[row[0]] {
                guard row[1] == "create", row[2] == created.description else {
                    throw Problem("Creation participants changed")
                }
            }
        }
    }

    /// A foreground up owns every participant, including reused containers.
    /// Require the original owners and the current assignments to agree.
    func checkForeground(
        _ targets: [String: ContainerID],
        operation: TransactionID,
        project: ProjectID
    ) throws {
        let members = try select(
            """
            SELECT p.service,p.container_id,coalesce(b.container_id,'')
            FROM operation_participants p LEFT JOIN service_bindings b
              ON b.project_id=p.project_id AND b.service=p.service AND b.reservation IS NULL
            WHERE p.operation_id=? AND p.project_id=? AND p.role IN ('member','create')
            ORDER BY p.service
            """,
            [operation.description, project.description]
        )
        let expected = targets.sorted { $0.key < $1.key }.map {
            [$0.key, $0.value.description, $0.value.description]
        }
        guard members == expected else { throw Problem("Foreground participants changed") }
    }

    func finishOperation(
        _ op: Operation,
        key: Key<Operation>,
        completion: OperationCompletion? = nil
    ) throws {
        let tx = op.change.id.description
        guard let owner = op.change.desired?.id else { throw Problem("Missing transaction owner") }
        try checkOperation(op, key: key.name, project: owner)
        // An open candidate is not a withdrawal. Only the cold-start owner
        // can finish an interrupted candidate without a live withdrawal.
        let inherited =
            completion?.id == op.change.id && completion?.project == op.change.project
            && completion?.inheritedProject == owner && completion?.committed == false
        if !op.committed, op.intent != nil, !inherited {
            // Participant cleanup may already have retired its disk. Check
            // the decision itself, not the pre-cleanup VM snapshot.
            guard try select("SELECT withdrawing FROM operations WHERE id=? AND committed=0", [tx]) == [["1"]]
            else { throw UnknownDecision(transaction: op.change.id) }
        }
        try recordOutcome(of: op)
        try put(key, nil)
        try change("DELETE FROM service_bindings WHERE reservation=?", [tx])
        try change("DELETE FROM operation_participants WHERE operation_id=?", [tx])
        for id in op.creating?.values.map({ $0.description }) ?? [] {
            try change(
                """
                DELETE FROM containers WHERE id=? AND NOT EXISTS(SELECT 1 FROM disks WHERE container_id=?)
                AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE container_id=?)
                """,
                [id, id, id]
            )
        }
        guard
            try change(
                "DELETE FROM operations WHERE id=? AND record_key=? AND committed=?",
                [tx, key.name, op.committed ? "1" : "0"]
            ) == 1
        else { throw Problem("Stale transaction completion") }
    }
}
