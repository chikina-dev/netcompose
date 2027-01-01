import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// Stored with the work that owns it, so a replacement never inherits an old budget.
struct RecoveryAttempts: Codable, Equatable {
    private(set) var started = 0
    var retryAt: Date?

    private init(started: Int) { self.started = started }
    init() {}

    var exhausted: Bool { !(0..<3).contains(started) }

    func reservingNext() throws -> Self {
        guard !exhausted else {
            throw Problem("Automatic recovery exhausted. Retry the affected operation.")
        }
        return Self(started: started + 1)
    }
}


extension ContainerFiles {
    enum CleanupStep: String {
        case abort, subnets
    }

    func cleanupAttempts(_ step: CleanupStep) -> Key<RecoveryAttempts> {
        Key("attempts/\(step.rawValue)", project)
    }

    func bindCleanup(
        _ step: CleanupStep,
        to id: TransactionID,
        in rows: Records,
        prior: RecoveryAttempts = RecoveryAttempts(),
        peer: InstanceID? = nil
    ) throws {
        guard try rows.get(cleanupAttempts(step)) == nil else { throw Problem("Cleanup already registered") }
        try rows.change(
            """
            INSERT INTO network_windows(project,kind,operation,attempts,due,peer)
            VALUES(?,?,?,?,nullif(?,''),nullif(?,''))
            """,
            [
                project, step.rawValue, id.description, String(prior.started), prior.deadlineValue,
                peer?.description ?? "",
            ]
        )
        if prior != RecoveryAttempts() { try rows.put(cleanupAttempts(step), prior) }
    }

    private func window(_ step: CleanupStep, id: TransactionID, in rows: Records) throws -> RecoveryAttempts {
        // Only the positively recorded, uncharged window permits a missing
        // dispatch receipt. Losing an existing receipt cannot reset its count.
        let saved = try rows.get(cleanupAttempts(step)) ?? RecoveryAttempts()
        guard
            try rows.select(
                """
                SELECT operation FROM network_windows WHERE project=? AND kind=? AND operation=?
                  AND attempts=? AND due IS nullif(?,'')
                """,
                [project, step.rawValue, id.description, String(saved.started), saved.deadlineValue]
            ) == [[id.description]]
        else { throw Problem("Unverified cleanup budget: \(project)/\(id)") }
        return saved
    }

    func settleCleanup(_ step: CleanupStep, id: TransactionID, in rows: Records) throws {
        _ = try window(step, id: id, in: rows)
        guard
            try rows.change(
                "DELETE FROM network_windows WHERE project=? AND kind=? AND operation=?",
                [project, step.rawValue, id.description]
            ) == 1
        else { throw Problem("Cleanup receipt changed") }
        try rows.put(cleanupAttempts(step), nil)
    }

    func cleanupExhausted(_ id: TransactionID) throws -> Bool {
        try db.read { rows in
            if try rows.get(abortKey) == id { return try window(.abort, id: id, in: rows).exhausted }
            if try rows.get(retirement)?.id == id { return try window(.subnets, id: id, in: rows).exhausted }
            return try pendingOperations(in: rows).first { $0.change.id == id }?.decisionAttempts?.exhausted
                == true
        }
    }

    func remoteAbortPeer(_ id: TransactionID, in rows: Records) throws -> InstanceID? {
        let result = try rows.select(
            "SELECT peer FROM network_windows WHERE project=? AND operation=? AND kind='abort' AND peer IS NOT NULL",
            [project, id.description]
        )
        guard let value = result.first?.first else { return nil }
        guard let uuid = UUID(uuidString: value) else { throw Problem("Invalid abort peer") }
        return InstanceID(uuid)
    }

    var remoteClaim: Key<RemoteAbort> { Key("remote-aborts", project) }

    func remoteAbort(_ id: TransactionID) throws -> RemoteAbort? {
        try db.read { rows in
            let claim = try rows.get(remoteClaim)
            let peer = try remoteAbortPeer(id, in: rows)
            if claim == nil && peer == nil { return nil }
            guard let claim, try rows.get(abortKey) == id, peer == claim.peer,
                claim.id == id, claim.project == project
            else { throw UnknownDecision(transaction: id) }
            return claim
        }
    }

    func requireExhaustedWithdrawal(_ expected: RemoteAbort, in rows: Records) throws {
        guard expected.project == project, try rows.get(abortKey) == expected.id,
            try rows.get(remoteClaim) == expected, try rows.get(abortTarget) == nil,
            try rows.get(abortRequest) == nil, try pendingOperations(in: rows).isEmpty,
            try remoteAbortPeer(expected.id, in: rows) == expected.peer,
            try window(.abort, id: expected.id, in: rows).exhausted
        else { throw UnknownDecision(transaction: expected.id) }
    }

    func ownsRemoteAbort(_ id: TransactionID) throws -> Bool {
        try db.read { rows in
            guard try rows.get(abortKey) == id else { return false }
            return try remoteAbortPeer(id, in: rows) != nil
        }
    }

    func adoptRemoteAbort(_ adoption: consuming AbortAdoption) throws {
        let observation = adoption.observation
        try db.update { rows in
            let id = observation.id
            let local = try projectMetadata(in: rows)
            guard local == nil || local?.id == observation.declaration,
                observation.project == project, try rows.get(abortKey) == nil,
                try rows.get(remoteClaim) == nil,
                try rows.get(abortTarget) == nil, try projectOperation(in: rows) == nil,
                try rows.select("SELECT 1 FROM operations WHERE id=?", [id.description]).isEmpty
            else { throw UnknownDecision(transaction: id) }
            try rows.saveEvidence(remoteClaim, observation)
            try rows.saveEvidence(abortKey, id)
            try bindCleanup(.abort, to: id, in: rows, peer: observation.peer)
        }
    }

    func decisionDelay(for id: TransactionID, clock: any LifecycleClock) throws -> Duration? {
        try db.read { rows in
            let budget: RecoveryAttempts?
            if try rows.get(abortKey) == id {
                budget = try window(.abort, id: id, in: rows)
            } else {
                guard let owner = try pendingOperations(in: rows).first(where: { $0.change.id == id })
                else { return nil }
                budget = owner.decisionAttempts
            }
            return (budget ?? RecoveryAttempts()).remainingDelay(at: clock.wallNow)
        }
    }

    func reserveDecision(_ attempt: DecisionAttempt) throws {
        switch attempt.subject {
        case .abort:
            try reserveCleanup(.abort, transaction: attempt.id, admission: attempt.dispatch)
        case .candidate(let change):
            try reserveCandidate(attempt.id, committing: change, admission: attempt.dispatch)
        }
    }

    func releaseDelay(for release: SubnetRelease, clock: any LifecycleClock) throws -> Duration? {
        try db.read { rows in
            guard try rows.get(retirement) == release else { return nil }
            let budget = try window(.subnets, id: release.id, in: rows)
            return budget.remainingDelay(at: clock.wallNow)
        }
    }

    func reserveRelease(_ release: SubnetRelease, under admission: NetworkDispatch) throws {
        try reserveCleanup(.subnets, transaction: release.id, expected: release, admission: admission)
    }

    private func reserveCleanup(
        _ step: CleanupStep,
        transaction: TransactionID,
        expected: SubnetRelease? = nil,
        admission: NetworkDispatch
    ) throws {
        try db.update { rows in
            let current =
                switch step {
                case .abort: try rows.get(abortKey)
                case .subnets: try rows.get(retirement) == expected ? expected?.id : nil
                }
            guard current == transaction else { throw Problem("Cleanup owner changed") }
            if let withdrawal = try admission.verify(transaction, project: project) {
                guard step == .abort, transaction == withdrawal.key.transaction,
                    try pendingWithdrawal(withdrawal.key, in: rows) == withdrawal.owner
                else { throw UnknownDecision(transaction: transaction) }
            }
            let prior = try window(step, id: transaction, in: rows)
            let now = admission.now
            guard !admission.initialOnly || prior == RecoveryAttempts() else {
                throw Problem("Release already dispatched")
            }
            // Adopting a remote prepare and reserving its first send are
            // separate commits. A failed reservation leaves the first
            // send unspent even if a different worker resumes it.
            let firstRemote =
                try step == .abort && prior == RecoveryAttempts()
                && remoteAbortPeer(transaction, in: rows) != nil
            let next = try prior.dispatching(automatic: admission.automatic && !firstRemote, at: now)
            guard
                try rows.change(
                    """
                    UPDATE network_windows SET attempts=?, due=nullif(?,'')
                    WHERE project=? AND kind=? AND operation=? AND attempts=?
                      AND (?='explicit' OR (attempts<3 AND (due IS NULL OR due<=?)))
                    """,
                    [
                        String(next.started), next.deadlineValue, project, step.rawValue,
                        transaction.description,
                        String(prior.started), admission.automatic ? "automatic" : "explicit",
                        String(now.timeIntervalSinceReferenceDate),
                    ]
                ) == 1
            else { throw Problem("Cleanup reservation refused") }
            try rows.put(cleanupAttempts(step), next)
        }
    }

    func allocationRecoveryExhausted(_ id: ContainerID) throws -> Bool {
        try db.read { rows in
            guard let intent = try rows.get(index), intent.id == id else {
                throw Problem("Allocation owner changed: \(service)")
            }
            return intent.allocationAttempts?.exhausted == true
        }
    }

    func allocationWait(_ id: ContainerID) throws -> AllocationWait? {
        try db.read { rows in
            guard let intent = try rows.get(index), intent.id == id, !intent.deleting else {
                throw Problem("Allocation owner changed: \(service)")
            }
            switch try intent.allocationRetry() {
            case .waiting(_, let wait): return wait
            case .exhausted: throw Problem("Automatic allocation retries exhausted: \(service)")
            case nil: return nil
            }
        }
    }

    func postponeAllocation(_ attempt: RestorationAttempt, until deadline: Date) throws {
        guard let record = try load() else { throw Problem("Missing allocation owner: \(service)") }
        try updateNetworkIntent(attempt.target) { intent in
            guard intent.allocationAttempts?.exhausted != true, intent.pendingCreation != true,
                intent.manuallyStopped == record.manuallyStopped,
                attempt.permitsAllocationWait(for: record, revision: intent.allocationRevision)
            else {
                throw Problem("Allocation superseded: \(service)")
            }
            intent.allocationPrerequisite = max(deadline, intent.allocationPrerequisite ?? deadline)
        }
    }

    func allocationRevision(_ id: ContainerID, matching pending: NetworkRelease?) throws -> UInt64 {
        try db.read { rows in
            guard let intent = try rows.get(index), !intent.deleting, intent.pendingCreation != true,
                intent.id == id, intent.networkRelease == pending, let current = try membership(in: rows),
                current[service] == .assigned(id)
            else { throw Problem("Allocation owner changed: \(service)") }
            try rows.checkDisk(intent, project: current.id, service: service)
            return intent.allocationRevision
        }
    }

    /// Reserving and charging are one write. A stop keeps the cancellation
    /// evidence but invalidates the right to send the original acquisition.
    func reserveAcquisition(_ admission: AllocationAdmission) throws {
        let id = admission.target
        let pending = admission.pending
        let revision = admission.revision
        try updateNetworkIntent(id) { rows, intent in
            guard intent.allocationRevision == revision, intent.pendingCreation != true,
                intent.networkRelease == nil,
                pending.isAcquisition(for: Owner(project: project, service: service), target: id)
            else { throw Problem("Stale allocation request: \(service)") }

            try checkAllocationCandidate(admission.candidate, owner: intent, in: rows)
            try admission.validateWindow(
                stopped: intent.manuallyStopped,
                history: intent.history,
                demand: intent.restart
            )
            if let clock = admission.recoveryClock {
                let now = clock.wallNow
                try rows.requireHostSlot(id, revision: revision, now: now)
                guard intent.allocationPrerequisite.map({ $0 <= now }) ?? true,
                    intent.allocationAttempts?.retryAt.map({ $0 <= now }) ?? true
                else { throw Problem("Allocation retry not due: \(service)") }

                var budget = try (intent.allocationAttempts ?? RecoveryAttempts()).reservingNext()
                if !budget.exhausted {
                    budget.retryAt = now.addingTimeInterval(budget.started == 1 ? 90 : 180)
                }
                intent.allocationPrerequisite = nil
                let stamp = HostReservation(revision: revision, time: now)
                intent.hostReservations = (intent.hostReservations ?? []) + [stamp]
                intent.allocationAttempts = budget
            }
            intent.networkRelease = pending
            intent.allocationDispatch = .reserved(admission.deliveryID)
        }
    }

    func finishAllocationRecovery(_ receipt: InactiveAllocation) throws {
        try updateNetworkIntent(receipt.target) { rows, intent in
            guard intent.allocationRevision == receipt.revision, intent.networkRelease == nil,
                try rows.allocation(for: receipt.target) == nil
            else { throw Problem("Network cleanup still pending") }
            intent.resetAllocation()
        }
    }

    private func reserveCandidate(
        _ id: TransactionID,
        committing change: NetworkChange?,
        admission: NetworkDispatch
    ) throws {
        try db.update { records in
            guard try admission.verify(id, project: project) == nil,
                var pending = try projectOperation(in: records), pending.change.id == id
            else {
                throw Problem("Stale recovery attempt: \(id)")
            }
            if let change {
                guard pending.committed, pending.change == change, change.project == project else {
                    throw UnknownDecision(transaction: id)
                }
            }
            guard !admission.initialOnly || pending.decisionAttempts == nil else {
                throw Problem("Decision already dispatched")
            }
            let now = admission.now
            // Cold withdrawal can be the first sender for an accepted
            // prepare. Keep the same initial delivery and retry window.
            let firstWithdrawal =
                !pending.committed && pending.requestID != nil && pending.decisionAttempts == nil
            let charge = admission.automatic && !firstWithdrawal
            let next = try (pending.decisionAttempts ?? RecoveryAttempts()).dispatching(
                automatic: charge,
                at: now
            )
            try records.advanceDecisionWindow(pending, to: next, automatic: charge, now: now)
            pending.decisionAttempts = next
            try records.put(operation, pending)
        }
    }
}


extension RecoveryAttempts {
    var deadlineValue: String { retryAt.map { String($0.timeIntervalSinceReferenceDate) } ?? "" }
    fileprivate var networkDelay: TimeInterval? { NetworkRetrySchedule.delay(after: started) }

    fileprivate func remainingDelay(at now: Date) -> Duration? {
        guard let networkDelay else { return nil }
        guard let retryAt else { return .seconds(networkDelay) }
        return NetworkRetrySchedule.remaining(until: retryAt, at: now)
    }

    /// The first send records a deadline without charging a retry. Rediscovery
    /// can still observe the peer, but cannot advance this durable deadline.
    fileprivate func dispatching(automatic: Bool, at now: Date) throws -> Self {
        if automatic, let retryAt, retryAt > now {
            throw NetworkRetryDeferred(until: retryAt)
        }
        var next = automatic ? try reservingNext() : self
        next.retryAt = next.networkDelay.map { now.addingTimeInterval($0) }
        return next
    }
}

extension Records {
    func importDecisionWindow(_ owner: Operation) throws {
        guard let prior = owner.decisionAttempts else { return }
        try change(
            "UPDATE operations SET decision_count=?,decision_due=nullif(?,'') WHERE id=? AND decision_count=-1",
            [String(prior.started), prior.deadlineValue, owner.change.id.description]
        )
    }

    func checkDecisionWindow(_ owner: Operation) throws {
        guard
            try select(
                "SELECT id FROM operations WHERE id=? AND decision_count=? AND decision_due IS nullif(?,'')",
                [
                    owner.change.id.description, String(owner.decisionAttempts?.started ?? -1),
                    owner.decisionAttempts?.deadlineValue ?? "",
                ]
            ) == [[owner.change.id.description]]
        else { throw Problem("Unverified decision budget: \(owner.change.id)") }
    }

    func advanceDecisionWindow(
        _ owner: Operation,
        to next: RecoveryAttempts,
        automatic: Bool,
        now: Date
    ) throws {
        guard
            try change(
                """
                UPDATE operations SET decision_count=?,decision_due=nullif(?,'')
                WHERE id=? AND decision_count=? AND decision_due IS nullif(?,'')
                  AND (?='explicit' OR (decision_count<3 AND (decision_due IS NULL OR decision_due<=?)))
                """,
                [
                    String(next.started), next.deadlineValue, owner.change.id.description,
                    String(owner.decisionAttempts?.started ?? -1),
                    owner.decisionAttempts?.deadlineValue ?? "",
                    automatic ? "automatic" : "explicit", String(now.timeIntervalSinceReferenceDate),
                ]
            ) == 1
        else { throw Problem("Decision reservation refused") }
    }
}
