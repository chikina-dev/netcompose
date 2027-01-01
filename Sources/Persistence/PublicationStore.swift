import Domain
import Foundation
import Lifecycle

extension Operation {
    /// Freeze the successful dispatches alongside the decision. A restart
    /// can have unsuccessful siblings. An up must cover every reserved VM.
    mutating func bindPublication(
        _ records: [Record],
        generations: [ContainerID: UUID],
        in rows: Records
    ) throws {
        var attempts = [String: UUID]()
        var remaining = generations
        for record in records {
            guard let attempt = remaining.removeValue(forKey: record.id) else { continue }
            if launchAttempts?[record.service] != attempt {
                let index = Key<Intent>("containers/" + change.project, record.service)
                guard let intent = try rows.get(index), intent.id == record.id,
                    intent.launchGeneration == attempt, intent.history?.dispatched == attempt
                else { throw Problem("No dispatch for \(record.service)") }
            }
            guard attempts.updateValue(attempt, forKey: record.service) == nil,
                try rows.change(
                    """
                    UPDATE operation_participants SET attempt=?
                    WHERE operation_id=? AND service=? AND live_id=? AND attempt IS NULL
                    """,
                    [attempt.uuidString, change.id.description, record.service, record.id.description]
                ) == 1
            else { throw Problem("Publication owner changed: \(record.service)") }
        }
        guard remaining.isEmpty, (launchAttempts ?? [:]).allSatisfy({ attempts[$0.key] == $0.value }) else {
            throw Problem("Activation does not cover dispatched generations")
        }
        launchAttempts = attempts.isEmpty ? nil : attempts
    }
}


/// A resumed explicit restart can run in a new local candidate. Its
/// authority still comes from the first candidate's immutable request.
struct PublicationDelivery {
    let started: Bool
    let reason: String
    let sameSource, sameCandidate: Bool

    func proves(_ action: Action) -> Bool {
        guard started && sameSource else { return false }
        switch action {
        case .up, .start: return reason == "activation" && sameCandidate
        case .restart: return reason == "restart"
        case .stop, .down, .exec: return false
        }
    }
}


/// Live exposure, final acknowledgement and cold recovery have different
/// sources of evidence. A missing live observation never proves absence.
enum PublicationReview {
    case live(PublicationProof)
    case decision(OperationCompletion)

    var completion: OperationCompletion {
        switch self {
        case .live(let publication): publication.decision
        case .decision(let receipt): receipt
        }
    }

    var retainsOperation: Bool {
        guard case .live(let proof) = self else { return false }
        return proof.disposition == .retain
    }

    var observations: [String: PublicationProof.Member] {
        guard case .live(let proof) = self else { return [:] }
        return proof.members
    }
}


extension Records {
    /// A historical result refers to its original delivery, not to the VM
    /// currently occupying the disk or service name.
    func hasDelivery(_ generation: PublishedGeneration, project: String, service: String) throws -> Bool {
        try select(
            """
            SELECT project_id,service,container_id FROM launch_deliveries
            WHERE attempt=? AND state='started'
            """,
            [generation.attempt.uuidString]
        ) == [[project, service, generation.container.description]]
    }

    /// The live observation is consumed by ProjectDecision. The store
    /// independently checks the pinned generation and the current command.
    func verifyPreservations(
        of operation: Operation,
        verified: [String: PublishedGeneration],
        membership: ProjectMembership
    ) throws {
        let expected = operation.intent?.members.filter { $0.value.demand == .preserve } ?? [:]
        guard verified.count == expected.count else { throw Problem("Missing preservation decision") }
        guard !expected.isEmpty else { return }

        let change = operation.change
        let request = try operation.requestID.flatMap { try activeRequest($0) }
        for (name, member) in expected {
            guard let generation = member.preserving,
                verified[name] == generation, member.prior == generation.container,
                try hasDelivery(generation, project: membership.id.description, service: name),
                membership[name] == .assigned(generation.container),
                let current = try get(Key<Intent>("containers/" + change.project, name)),
                current.id == generation.container, current.launchGeneration == generation.attempt,
                current.commandRevision == operation.launchRevisions?[name],
                !current.manuallyStopped, !current.deleting, current.pendingCreation != true,
                current.history?.lastExit?.generation != generation.attempt
            else { throw Problem("Preserved generation changed: \(name)") }
            if operation.requestID != nil {
                guard let request, request.retained?[name] == generation,
                    request.expectedRevisions[name] == current.commandRevision
                else { throw Problem("Preservation command changed: \(name)") }
            }
        }
    }

    /// A participant flag indexes a decision. It cannot prove that the
    /// group was exposed. Only the publishing transaction writes both.
    func checkPublicationIndex(_ operation: Operation) throws {
        let grants = operation.publishedAttempts ?? [:]
        let attempts = operation.launchAttempts ?? [:]
        let indexed = try select(
            """
            SELECT service,attempt FROM operation_participants
            WHERE operation_id=? AND published=1 ORDER BY service
            """,
            [operation.change.id.description]
        )
        let expected = grants.sorted { $0.key < $1.key }.map { [$0.key, $0.value.uuidString] }
        guard indexed == expected,
            grants.isEmpty || operation.committed,
            grants.allSatisfy({ attempts[$0.key] == $0.value }),
            operation.localTargets != nil || grants.isEmpty || grants == attempts
        else { throw Problem("Unverified publication group: \(operation.change.id)") }
    }

    /// Keeping a decision for further cleanup does not defer its
    /// publication evidence. Every exposed group has the same durable seal.
    func verifyRetainedPublication(_ operation: Operation, at key: Key<Operation>, project: ProjectID) throws
    {
        guard let saved = try get(key), saved.change == operation.change, saved.committed,
            saved.requestID == operation.requestID, saved.publishedAttempts == operation.publishedAttempts
        else { throw Problem("Publication owner changed") }
        try checkOperation(saved, key: key.name, project: project)
        if saved.localTargets == nil, saved.intent?.action == .up {
            try recordOutcome(of: saved)
        }
        try checkPublicationIndex(saved)
        if let id = saved.requestID, try !hasMatchingReceipts(id) {
            throw Problem("Publication receipt changed")
        }
    }

    /// The indexed attempt, current assignment and durable guest outcome
    /// must agree in the same write that authorizes visibility.
    func verifyPublication(_ op: Operation, using review: PublicationReview) throws -> [String: UUID] {
        let receipt = review.completion
        guard receipt.committed, op.committed, receipt.id == op.change.id,
            receipt.project == op.change.project,
            receipt.inheritedProject == nil || receipt.inheritedProject == op.change.desired?.id
        else { throw Problem("Foreign publication decision") }

        var published = op.publishedAttempts ?? [:]
        if receipt.inheritedProject != nil, let foreground = op.foreground {
            for (service, id) in foreground {
                let key = Key<Intent>("containers/" + op.change.project, service)
                guard let intent = try get(key), intent.id == id, intent.manuallyStopped else {
                    throw Problem("Missing inherited foreground stop for \(service)")
                }
            }
        }
        let transaction = op.change.id.description
        let participants = try select(
            """
            SELECT p.service, p.container_id, p.attempt, p.published, coalesce(b.container_id,''),
                   d.state IS 'started' AND d.project_id IS p.project_id
                     AND d.service IS p.service AND d.container_id IS p.container_id,
                   coalesce(d.reason,''), d.source IS p.operation_id, d.candidate IS p.operation_id
            FROM operation_participants p LEFT JOIN launch_deliveries d ON d.attempt=p.attempt
            LEFT JOIN service_bindings b
              ON b.project_id=p.project_id AND b.service=p.service AND b.reservation IS NULL
            WHERE p.operation_id=? AND p.attempt IS NOT NULL
            """,
            [transaction]
        )
        var expected = op.launchAttempts ?? [:]
        var observations = review.observations
        let partial = op.localTargets != nil && review.retainsOperation
        var verified = [(name: String, id: ContainerID, attempt: UUID)]()
        var missing = false

        for row in participants {
            let name = row[0]
            guard let attempt = expected.removeValue(forKey: name), attempt.uuidString == row[2] else {
                throw Problem("Publication attempt changed: \(name)")
            }
            // Independent starts can publish despite a sibling waiting for repair.
            let observed = observations.removeValue(forKey: name)
            if partial && observed == nil { continue }
            guard row[1] == row[4], let project = op.change.desired?.id,
                let intent = try get(Key<Intent>("containers/" + op.change.project, name)),
                intent.id.description == row[1], !intent.deleting, intent.pendingCreation != true
            else { throw Problem("Publication participant changed: \(name)") }
            try checkDisk(intent, project: project, service: name)
            if let origin = op.intent, origin.operation != nil {
                let delivery = PublicationDelivery(
                    started: row[5] == "1",
                    reason: row[6],
                    sameSource: row[7] == "1",
                    sameCandidate: row[8] == "1"
                )
                guard delivery.proves(origin.action) else {
                    throw Problem("Publication delivery changed: \(name)")
                }
            }
            if row[3] == "1", observed == nil { continue }
            guard intent.launchGeneration == attempt, try get(LogCheckpoint.key(intent.id)) == nil else {
                throw Problem("Unconfirmed publication generation or logs: \(name)")
            }
            if receipt.inheritedProject != nil {
                // The home lock proves absence. Only a corresponding stop
                // or an exit of this generation can also prove publication.
                try intent.verifiedHistory()
                guard intent.manuallyStopped || intent.history?.lastExit?.generation == attempt else {
                    missing = true
                    continue
                }
            } else {
                guard let observed else {
                    throw Problem("Missing publication evidence: \(name)")
                }
                try intent.checkPublication(observed, attempt: attempt)
            }
            if row[3] == "1" { continue }
            verified.append((name, intent.id, attempt))
        }
        guard expected.isEmpty, observations.isEmpty else { throw Problem("Publication group changed") }
        // A group may retain its committed disks without ever being exposed.
        // Independent starts retain their own individual receipts.
        if missing && op.localTargets == nil { return published }
        for (name, id, attempt) in verified {
            guard
                try change(
                    """
                    UPDATE operation_participants SET published=1
                    WHERE operation_id=? AND service=? AND attempt=? AND published=0
                    """,
                    [transaction, name, attempt.uuidString]
                ) == 1
            else {
                throw Problem("Publication changed: \(name)")
            }
            published[name] = attempt
            if partial { try observePublication(op, service: name, target: id) }
        }
        return published
    }
}


extension Intent {
    fileprivate func checkPublication(_ member: PublicationProof.Member, attempt: UUID) throws {
        guard member.id == id, member.attempt == attempt else { throw Problem("Stale publication") }
        try verifiedHistory()
        switch member.state {
        case .running where !manuallyStopped && history?.lastExit?.generation != attempt: return
        case .stopped where manuallyStopped: return
        case .exited where history?.lastExit?.generation == attempt: return
        default: throw Problem("Guest outcome changed before publication")
        }
    }
}
