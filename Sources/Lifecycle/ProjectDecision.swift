import Domain
import Foundation
import NetworkAPI

/// A controller projects one fact for its own generation under the group
/// lock. No controller, mutation permit or runtime handle reaches the rule.
enum DecisionEvidence: Sendable {
    case launched(ProjectDecision.Launch)
    case stopped(StoppedTarget)
    case preserved(Preservation)
}

/// The journal borrows this value only for the synchronous decision.
package struct ProjectDecision: ~Copyable, Sendable {
    package struct Launch: Sendable {
        let owner: Owner
        let transaction: TransactionID
        let allocation: Lease?
        package let record: Record
        package let restored: RestartHistory?
        package let generation: UUID
        package let restartAttempt: UUID?
    }

    package let transaction: TransactionID
    package let stopped: [StoppedTarget]
    package let launches: [Launch]
    package let preserved: [String: PublishedGeneration]
    package let leases: [Owner: Lease]
    package let snapshot: CandidateSnapshot
    package let foreground: [String]

    fileprivate init(
        _ candidate: CandidateSnapshot,
        evidence: [DecisionEvidence]
    ) throws {
        guard candidate.canDecide, var leases = candidate.status.prepared else {
            throw Problem("Incomplete candidate decision")
        }
        let request = candidate.request
        let intent = candidate.intent
        var remaining = candidate.status.members.filter { $0.value.resident || $0.value.stopped }
        var kept = [String: PublishedGeneration]()
        var stopped = [StoppedTarget]()
        var launches = [Launch]()
        for fact in evidence {
            switch fact {
            case .launched(let launch):
                let owner = launch.owner
                guard owner.project == request.project, launch.transaction == request.id,
                    let expected = remaining.removeValue(forKey: owner.service),
                    owner.service == launch.record.service, expected.target.id == launch.record.id,
                    expected.attempt == launch.generation, let attachment = expected.attachment,
                    attachment == launch.allocation
                else { throw Problem("Activation evidence changed: \(owner.service)") }
                if intent.action == .start || intent.action == .restart { leases[owner] = attachment }
                launches.append(launch)
            case .preserved(let member):
                let name = member.owner.service
                guard member.owner.project == request.project,
                    intent.members[name]?.preserving == member.expected,
                    kept.updateValue(member.expected, forKey: name) == nil
                else { throw Problem("Preserved member changed: \(name)") }
            case .stopped(let target):
                guard target.owner.project == request.project, target.transaction == request.id,
                    let expected = remaining.removeValue(forKey: target.owner.service),
                    expected.stopped, expected.target.id == target.id
                else { throw Problem("Stop evidence changed: \(target.owner.service)") }
                stopped.append(target)
            }
        }
        guard remaining.isEmpty else { throw Problem("Missing project decision evidence") }
        let expected = intent.members.filter { $0.value.demand == .preserve }
        guard kept.count == expected.count, kept.keys.allSatisfy({ expected[$0] != nil }) else {
            throw Problem("Incomplete preservation evidence")
        }
        preserved = kept
        transaction = request.id
        self.stopped = stopped
        self.launches = launches
        self.leases = leases
        snapshot = candidate
        foreground = intent.foreground ? intent.order : []
    }
}


extension ProjectJournal {
    func commitActivation(
        _ current: CandidateSnapshot,
        evidence: [DecisionEvidence],
        command: (any CommandAuthority)?
    ) throws {
        try Task.checkCancellation()
        let proposal = try ProjectDecision(current, evidence: evidence)
        let checks = evidence.compactMap { fact -> Preservation? in
            guard case .preserved(let member) = fact else { return nil }
            return member
        }
        do {
            try LaunchScope.withStableExecutions(checks.map(\.scope)) {
                for check in checks where !check.source.stillPublishes(check.expected) {
                    throw Problem("Preserved VM no longer running: \(check.owner.service)")
                }
                if let command {
                    try command.commit { try decide(proposal) }
                } else {
                    try decide(proposal)
                }
            }
        } catch {
            switch try? activationDecision(proposal.transaction) {
            case .committed: return
            case .abortable: throw error
            case .unknown, nil: throw UnknownDecision(transaction: proposal.transaction)
            }
        }
    }
}
