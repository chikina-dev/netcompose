import Domain
import Foundation
import Lifecycle
import NetworkAPI

extension CandidateStatus {
    func declaredAllocations(_ requirements: [Owner: [Attachment]]) -> [Owner: [Attachment]] {
        requirements.filter { owner, _ in
            guard let member = members[owner.service] else { return false }
            return member.allocationRequested || member.allocated
        }
    }
}

/// Status belongs to the participant row. Its identity and last observation
/// revision are checked independently of the encoded resource facts.
extension Records {
    func candidateStatus(_ operation: Operation, intent: ProjectIntent) throws -> CandidateSnapshot {
        let transaction = operation.change.id.description
        let initial = try CandidateStatus(intent: intent, creating: operation.creating ?? [:])
        guard
            let header = try select(
                "SELECT resource_revision,coalesce(network_status,''),withdrawing FROM operations WHERE id=?",
                [transaction]
            ).first, let revision = UInt64(header[0])
        else { throw Problem("Missing candidate revision") }

        let requirements = try intent.networkRequirements(in: operation.change.project)
        let preparationRevision = UInt64(requirements.count) + 1
        let prepared =
            header[1].isEmpty
            ? initial.prepared
            : try JSONDecoder().decode([Owner: Lease].self, from: Data(header[1].utf8))
        let rows = try select(
            """
            SELECT service,container_id,observed_revision,coalesce(resource_status,'')
            FROM operation_participants WHERE operation_id=?
            """,
            [transaction]
        )
        if let prepared {
            guard Set(prepared.keys) == Set(operation.change.requests.keys),
                prepared.allSatisfy({ owner, lease in
                    owner == lease.owner && lease.requests == operation.change.requests[owner]
                        && (operation.change.instance == nil || lease.instance == operation.change.instance)
                })
            else { throw Problem("Network status changed") }
        }
        var members = [String: CandidateStatus.Member]()
        var observedRevisions = Set<UInt64>()
        var latest: UInt64 = header[1].isEmpty ? 0 : preparationRevision
        for row in rows {
            let name = row[0]
            guard let original = initial.members[name], original.target.id.description == row[1],
                let observed = UInt64(row[2]), observed <= revision
            else {
                throw Problem("Candidate participant changed: \(name)")
            }
            let member =
                observed == 0
                ? original
                : try CandidateStatus.Member(
                    reading: Data(row[3].utf8),
                    expecting: original.target,
                    in: intent,
                    project: operation.change.project
                )
            if observed != 0 {
                let owner = Owner(project: operation.change.project, service: name)
                if observed < preparationRevision, intent.action == .up {
                    guard member.allocationRequested, requirements[owner] != nil else {
                        throw Problem("Foreign allocation declaration")
                    }
                } else if prepared == nil || (intent.action == .up && observed == preparationRevision) {
                    throw Problem("Missing network preparation")
                }
                guard observedRevisions.insert(observed).inserted else {
                    throw Problem("Overlapping or premature resource observation")
                }
            }
            if let attempt = member.attempt {
                try checkAttempt(attempt, owner: member.target, in: operation)
            }
            members[name] = member
            latest = max(latest, observed)
        }
        let status = CandidateStatus(revision: revision, members: members, prepared: prepared)
        let requested = status.declaredAllocations(requirements)
        guard requested == operation.change.requests,
            prepared == nil || requested == requirements,
            prepared != nil || revision == UInt64(requested.count)
        else { throw Problem("Network participant set changed") }
        guard latest == revision, members.count == initial.members.count else {
            throw Problem("Incomplete candidate observations")
        }
        let decision: CandidateSnapshot.Decision =
            operation.committed ? .committed : header[2] == "1" ? .withdrawing : .open
        try intent.validate(order: intent.order, observations: members, failed: Set(status.failures.keys))
        return CandidateSnapshot(intent, operation.change, status, decision: decision)
    }


    func checkAttempt(_ attempt: UUID, owner: CandidateMember, in operation: Operation) throws {
        guard let project = operation.change.desired?.id,
            try select(
                """
                SELECT state FROM launch_deliveries
                WHERE attempt=? AND project_id=? AND service=? AND container_id=? AND candidate=?
                """,
                [
                    attempt.uuidString, project.description, owner.name,
                    owner.id.description, operation.change.id.description,
                ]
            ) == [["started"]]
        else { throw Problem("Observation has no matching VM delivery") }
        if operation.launchAttempts?[owner.name] == attempt { return }
        let index = Key<Intent>("containers/" + operation.change.project, owner.name)
        guard let value = try get(index), value.id == owner.id, value.launchGeneration == attempt,
            value.history?.dispatched == attempt || value.history?.lastExit?.generation == attempt
        else { throw Problem("Observation has no matching dispatch") }
    }

    func record(
        _ observation: ResourceObservation,
        from writer: ResourceKey,
        in snapshot: CandidateSnapshot
    ) throws -> CandidateStatus {
        var next = snapshot.status
        try next.record(observation, from: writer, for: snapshot.intent, change: snapshot.request)
        let tx = snapshot.request.id.description
        let previous = String(snapshot.status.revision)
        let revision = String(next.revision)

        func encode<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }

        switch observation {
        case .network(_, let leases):
            guard
                try change(
                    """
                    UPDATE operations SET network_status=?, resource_revision=?
                    WHERE id=? AND committed=0 AND withdrawing=0 AND resource_revision=? AND network_status IS NULL
                    """,
                    [encode(leases), revision, tx, previous]
                ) == 1
            else { throw Problem("Network preparation already observed") }

        case .container(let owner, _), .disk(let owner, _), .allocation(let owner, _),
            .failed(let owner, _):
            guard let member = next.members[owner.name],
                try change(
                    """
                    UPDATE operations SET resource_revision=?
                    WHERE id=? AND committed=0 AND withdrawing=0 AND resource_revision=?
                    """,
                    [revision, tx, previous]
                ) == 1,
                try change(
                    """
                    UPDATE operation_participants SET observed_revision=?,resource_status=?
                    WHERE operation_id=? AND service=? AND container_id=? AND live_id=container_id
                    AND observed_revision<=?
                    """,
                    [revision, encode(member), tx, owner.name, owner.id.description, previous]
                ) == 1
            else { throw Problem("Participant no longer owns the observation") }
            if case .failed = observation, snapshot.intent.action == .restart,
                snapshot.intent.operation != nil
            {
                try rejectUndispatchedRestart(owner, in: snapshot)
            }
        }
        return next
    }
}
