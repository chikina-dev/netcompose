import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A stop remains ordered even after the last member has acknowledged it.
/// Unversioned records predate command heads and start at revision zero.
struct CommandHead: Codable, Equatable {
    let revision: UInt64
    let operation: TransactionID
    var restartRequest: UUID?
    var priorAllocationRevision: UInt64?

    /// A new command supersedes the entire head, including its last adoption.
    var adoption: Adoption?

    struct Adoption: Codable, Equatable {
        let decision: TransactionID
        let candidate: TransactionID
        let attempt: UUID
    }
}

extension Intent {
    var commandRevision: UInt64 { head?.revision ?? 0 }

    /// A speculative up takes command precedence immediately. Until the
    /// new declaration commits the old policy still owns its allocation wait.
    var allocationRevision: UInt64 { head?.priorAllocationRevision ?? commandRevision }

    mutating func advanceHead(to operation: TransactionID, staging: Bool = false) throws {
        guard commandRevision < .max, head?.operation != operation else {
            throw Problem("Invalid command sequence")
        }
        head = CommandHead(
            revision: commandRevision + 1,
            operation: operation,
            priorAllocationRevision: staging ? allocationRevision : nil
        )
    }
}


extension ContainerFiles {
    func restartSnapshot(_ targets: [String: ContainerID]) throws -> RestartOperation {
        try db.read { try restartSnapshot(targets, in: $0) }
    }

    func restartSnapshot(_ targets: [String: ContainerID], in rows: Records) throws -> RestartOperation {
        guard !targets.isEmpty, let current = try membership(in: rows) else {
            throw Problem("Missing restart targets")
        }
        var captured = [String: RestartOperation.Target]()
        for (service, id) in targets {
            let key = Key<Intent>(index.namespace, service)
            guard current[service] == .assigned(id), let intent = try rows.get(key),
                intent.id == id, !intent.deleting, intent.pendingCreation != true
            else { throw Problem("Restart owner changed: \(service)") }
            try rows.checkDisk(intent, project: current.id, service: service)
            try intent.verifiedHistory()
            if case .dispatched = intent.restart { throw Problem("Unresolved restart: \(service)") }
            if case .requested(let source) = intent.restart {
                try rows.checkRestartRequest(
                    intent,
                    source: source.description,
                    service: service,
                    project: project,
                    membership: current
                )
                if intent.head?.restartRequest != nil { throw Problem("Restart already pending: \(service)") }
            }
            captured[service] = RestartOperation.Target(id: id, revision: intent.commandRevision)
        }
        return RestartOperation(project: current.id, targets: captured)
    }

    func acceptRestart(
        _ change: NetworkChange,
        expecting expected: RestartOperation,
        intent: ProjectIntent? = nil,
        submission: OperationRequest? = nil
    ) throws -> NetworkChange {
        let targets = expected.targets.mapValues(\.id)
        return try register(
            change,
            creating: [],
            deleting: [:],
            declaration: nil,
            replacement: expected,
            localTargets: targets,
            participants: Set(targets.keys),
            intent: intent,
            submission: submission
        )
    }

    func recordRestart(
        _ request: TransactionID,
        expecting expected: RestartOperation,
        declarations: ProjectIntent? = nil,
        in rows: Records
    ) throws {
        let targets = expected.targets.mapValues(\.id)
        guard try restartSnapshot(targets, in: rows) == expected, let membership = try membership(in: rows)
        else {
            throw Problem("Restart superseded before acceptance")
        }
        try supersedeStops(targets, in: rows)
        for name in targets.keys {
            let key = Key<Intent>(index.namespace, name)
            guard var intent = try rows.get(key) else { throw Problem("Missing restart owner") }
            try rows.bindRestartDependencies(
                request,
                intent: intent,
                boot: declarations?.members[name]?.boot,
                in: membership
            )
            try rows.supersedeRestart(intent, service: name)
            try intent.advanceHead(to: request)
            intent.head?.restartRequest = declarations?.operation
            intent.restart = .requested(request)
            try rows.put(key, intent)
        }
    }
}


extension Operation {
    /// The durable request determines whether dispatch evidence is mandatory.
    /// A caller cannot omit it to turn a replacement into an ordinary start.
    func verifyReplacement(
        of record: Record,
        in project: ProjectID,
        current: Intent,
        attempt: UUID?
    ) throws {
        if let replacement {
            guard replacement.project == project,
                let target = replacement.targets[record.service], target.id == record.id,
                let head = current.head, head.operation == change.id,
                head.revision > 0, head.revision - 1 == target.revision, attempt != nil
            else { throw Problem("Missing or superseded restart: \(record.service)") }
        }
        if let attempt, current.restart != .dispatched(attempt) {
            throw Problem("Restart superseded before activation: \(record.service)")
        }
    }
}


extension Records {
    /// A terminal failure belongs to this member only. Neither a dependency
    /// wait nor loss of the command task is evidence of failure. A dispatched
    /// VM keeps its own reconciliation obligation even after rejection.
    func rejectUndispatchedRestart(_ target: CandidateMember, in snapshot: CandidateSnapshot) throws {
        let key = Key<Intent>("containers/" + snapshot.request.project, target.name)
        guard var owner = try get(key), owner.id == target.id else {
            throw Problem("Failed replacement owner changed: \(target.name)")
        }
        let request = snapshot.request.id
        guard owner.head?.operation == request, owner.restart == .requested(request) else { return }
        owner.restart = nil
        try put(key, owner)
    }

    /// Revocation of an earlier retry, admission of the new command and
    /// assignment of every member share one transaction.
    func supersedePredecessors(_ intent: ProjectIntent, namespace: String) throws {
        for (name, member) in intent.members {
            guard let previous = member.predecessor, previous.retry != nil || previous.request != nil else {
                continue
            }
            let key = Key<Intent>(namespace, name)
            guard var current = try get(key), current.id == previous.target,
                member.prior == current.id, member.demand.starts, !current.deleting
            else { throw Problem("Previous service owner changed: \(name)") }
            if let request = previous.request {
                guard intent.action == .start, current.restart == .requested(request) else {
                    throw Problem("Restart demand changed: \(name)")
                }
                try supersedeRestart(current, service: name)
                current.restart = nil
            }
            if let retry = previous.retry {
                guard !current.manuallyStopped, try current.verifiedHistory() == retry else {
                    throw Problem("Retry history changed: \(name)")
                }
                current.history = RestartHistory()
            }
            try put(key, current)
        }
    }
}
