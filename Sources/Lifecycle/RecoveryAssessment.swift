import Domain
import NetworkAPI

package enum RecoveryState: String, CaseIterable, Sendable {
    case healthy = "Healthy"
    case recovering = "Recovering"
    case pending = "Pending"
    case blocked = "Blocked"
    case quarantined = "Quarantined"
}


package struct RecoveryEvidence: Sendable {
    package var quarantine: String?
    package var blockers = [String]()
    package var remaining = [String]()
    package var active = false

    package init() {}
}

package struct RecoveryAssessment: Sendable {
    package let state: RecoveryState
    package let reasons: [String]

    package var description: String {
        ([state.rawValue] + reasons).joined(separator: ", ")
    }
}


extension RecoveryPlanner {
    package static func projects(local: Set<String>, network: NetworkSnapshot?) -> Set<String> {
        guard let network else { return local }
        return local.union(network.transactions.values)
            .union(network.leases.keys.filter { $0 != .builder }.map(\.project))
            .union(network.bindings.keys.filter { $0 != .builder }.map(\.project))
    }

    package static func unresolvedOwners(
        in network: NetworkSnapshot,
        scope: Set<String>,
        expected: Set<Owner>
    ) -> Set<Owner> {
        let observed = Set(network.leases.keys).union(network.bindings.keys)
        return observed.subtracting(expected).filter { scope.contains($0.project) }
    }

    package static func assess(_ evidence: RecoveryEvidence) -> RecoveryAssessment {
        let state: RecoveryState
        if evidence.quarantine != nil {
            state = .quarantined
        } else if !evidence.blockers.isEmpty {
            state = .blocked
        } else if evidence.active {
            state = .recovering
        } else {
            state = evidence.remaining.isEmpty ? .healthy : .pending
        }

        let reasons = [evidence.quarantine].compactMap { $0 } + evidence.blockers + evidence.remaining
        return RecoveryAssessment(state: state, reasons: reasons)
    }
}


package struct RecoveryPlan: ~Copyable {
    package let targets: [String]
    private let instance: InstanceID

    package init(selected: String, local: Set<String>, network: NetworkSnapshot) throws {
        let observed = RecoveryPlanner.projects(local: local, network: network)
        guard selected.isEmpty || observed.contains(selected) else {
            throw Problem("Unknown project: \(selected)")
        }
        targets = selected.isEmpty ? observed.sorted() : [selected]
        instance = network.instance
    }

    package consuming func applied(failures: [String]) -> AppliedRecovery {
        AppliedRecovery(targets: targets, instance: instance, failures: failures)
    }
}


package struct AppliedRecovery: ~Copyable {
    package let targets: [String]
    private let instance: InstanceID
    private let failures: [String]

    fileprivate init(targets: [String], instance: InstanceID, failures: [String]) {
        self.targets = targets
        self.instance = instance
        self.failures = failures
    }

    /// The plan fixes the scope. Each observed owner must supply its own
    /// verification and the result must cover the stored assignment set.
    package consuming func verify(
        in snapshot: NetworkSnapshot,
        store: any HomeInspection,
        members: [Controller],
        additionalFailures: [String]
    ) async throws -> VerifiedRecovery {
        var seen = [Owner: ContainerID]()
        var issues = additionalFailures
        let remaining = try store.unfinishedProjects()
        for member in members {
            let owner = member.owner
            guard targets.contains(owner.project) else { throw Problem("Unexpected recovery member") }
            do {
                if let id = try await member.verifyRecovery(in: snapshot) {
                    guard seen.updateValue(id, forKey: owner) == nil else {
                        throw Problem("Duplicate recovery member")
                    }
                }
            } catch {
                issues.append("\(owner.project)/\(owner.service): \(error)")
            }
        }
        for name in targets {
            if remaining.contains(name) { issues.append("\(name): unresolved storage or operation") }
            let membership = try store.membership(project: name)
            let assigned = membership?.services.compactMapValues(\.id) ?? [:]
            let observed = seen.filter { $0.key.project == name }
            guard assigned.count == observed.count,
                observed.allSatisfy({ assigned[$0.key.service] == $0.value })
            else {
                issues.append("\(name): recovery membership changed")
                continue
            }
        }
        try Task.checkCancellation()
        return try verify(in: snapshot, expected: Set(seen.keys), additionalFailures: issues)
    }

    consuming func verify(
        in snapshot: NetworkSnapshot,
        expected: Set<Owner>,
        additionalFailures: [String]
    ) throws -> VerifiedRecovery {
        guard snapshot.instance == instance else { throw Problem("Network service changed during recovery") }
        var errors = failures + additionalFailures
        let scope = Set(targets)
        for (id, name) in snapshot.transactions where scope.contains(name) {
            errors.append("\(name): unresolved network transaction \(id)")
        }
        for owner in RecoveryPlanner.unresolvedOwners(in: snapshot, scope: scope, expected: expected) {
            errors.append("\(owner.project)/\(owner.service): unresolved network owner")
        }
        guard errors.isEmpty else { throw Problem(errors.sorted().joined(separator: "\n")) }
        return VerifiedRecovery(targets, network: snapshot)
    }
}

package struct VerifiedRecovery: ~Copyable {
    package let targets: [String]
    let network: NetworkSnapshot

    fileprivate init(_ targets: [String], network: NetworkSnapshot) {
        self.targets = targets
        self.network = network
    }
}
