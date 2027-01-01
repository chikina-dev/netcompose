import Domain
import Foundation
import Lifecycle

/// A dependency may be retired while its consumer still has an outstanding
/// exit or replacement. The witness therefore outlives the live binding.
private enum DependencyOrigin {
    case restart(TransactionID)
    case vm(UUID)
    case imported

    func key(_ id: ContainerID) -> [String] {
        switch self {
        case .restart(let tx): [id.description, "restart", tx.description]
        case .vm(let attempt): [id.description, "vm", attempt.uuidString]
        case .imported: [id.description, "vm", "imported"]
        }
    }
}

extension Intent {
    // A directory import has no VM attempt. Its initial bindings still
    // belong to this disk and must never be inferred again on cold start.
    fileprivate var priorDependencies: DependencyOrigin {
        launchGeneration.map(DependencyOrigin.vm) ?? .imported
    }
}

extension Records {
    private func dependencies(of id: ContainerID, from origin: DependencyOrigin) throws -> [[String]] {
        try select(
            """
            SELECT service,dependency_id FROM launch_dependencies
            WHERE container_id=? AND origin=? AND source=? ORDER BY service
            """,
            origin.key(id)
        )
    }

    fileprivate func bindDependencies(
        _ names: [String],
        of id: ContainerID,
        to origin: DependencyOrigin,
        in membership: ProjectMembership
    ) throws {
        for name in names {
            guard let target = membership[name].id, target != id,
                try change(
                    """
                    INSERT INTO launch_dependencies(container_id,origin,source,service,dependency_id)
                    VALUES(?,?,?,?,?)
                    """,
                    origin.key(id) + [name, target.description]
                ) == 1
            else { throw Problem("Missing launch dependency: \(name)") }
        }
    }

    fileprivate func checkDependencies(
        of record: Record,
        from origin: DependencyOrigin,
        in membership: ProjectMembership
    ) throws {
        let expected = try dependencies(of: record.id, from: origin)
        let actual = try record.boot.spec.dependsOn.sorted().map { name in
            guard let target = membership[name].id else { throw Problem("Missing dependency: \(name)") }
            return [name, target.description]
        }
        guard expected == actual else { throw Problem("Launch dependencies changed: \(record.service)") }
    }

    /// The imported configuration contains only names. Freeze the verified assignments
    /// at conversion. Missing peers stay unbound even after a name is reused.
    func importDependencies(_ names: [String], of intent: Intent, in membership: ProjectMembership) throws {
        guard !names.isEmpty, !intent.deleting, intent.pendingCreation != true else { return }
        let assigned = names.filter {
            if case .assigned = membership[$0] { return true }
            return false
        }
        try bindDependencies(assigned, of: intent.id, to: intent.priorDependencies, in: membership)
        if case .requested(let request) = intent.restart {
            try bindDependencies(assigned, of: intent.id, to: .restart(request), in: membership)
        }
    }

    func bindRestartDependencies(
        _ request: TransactionID,
        intent: Intent,
        boot: BootConfig?,
        in membership: ProjectMembership
    ) throws {
        // An unversioned restart has no proposed spec. Recover just the
        // dependency names from the preceding VM, then bind at acceptance.
        let names =
            try boot?.spec.dependsOn
            ?? dependencies(of: intent.id, from: intent.priorDependencies).map { $0[0] }
        try bindDependencies(names, of: intent.id, to: .restart(request), in: membership)
    }
}

extension ContainerFiles {
    func restorationMembership(for record: Record) throws -> ProjectMembership {
        try db.read { rows in
            let intent = try restartOwner(in: rows, id: record.id)
            guard let current = try membership(in: rows), current[service] == .assigned(record.id) else {
                throw Problem("Missing restoration owner")
            }
            let origin: DependencyOrigin
            if case .requested(let request) = intent.restart {
                try rows.checkRestartRequest(
                    intent,
                    source: request.description,
                    service: service,
                    project: project,
                    membership: current
                )
                origin = .restart(request)
            } else {
                origin = intent.priorDependencies
            }
            try rows.checkDependencies(of: record, from: origin, in: current)
            return current
        }
    }
}


extension Records {
    /// A timer must not be created from a damaged payload, even if SQL would
    /// reject the eventual dispatch. Compare in SQLite's numeric domain.
    enum RetryRead { case history, execution }

    func verifyRetryWindow(of intent: Intent, for use: RetryRead = .execution) throws {
        let history = try intent.verifiedHistory()
        guard let exit = history.unconsumed else { return }
        let earliest = history.window?.earliest ?? Date.distantPast
        let remaining = history.window?.remaining ?? (Int.max - history.attempts)
        // The independent budget may already prohibit delivery while the
        // historical exit remains readable. It cannot grant extra attempts.
        guard
            try select(
                """
                SELECT 1 FROM retry_windows
                WHERE container_id=? AND generation=? AND earliest=?
                    AND remaining BETWEEN ? AND ? AND attempts=?
                """,
                [
                    intent.id.description, exit.generation.uuidString, String(earliest.timeIntervalSince1970),
                    use == .history ? "0" : String(remaining), String(remaining), String(history.attempts),
                ]
            ) == [["1"]]
        else { throw Problem("Unverified retry window: \(intent.id)") }
    }

    /// The retry guard outlives the timer that wakes the controller. Neither
    /// a fresh timer nor a stale proposal can advance this stored boundary.
    func recordRetryWindow(_ history: RestartHistory, for id: ContainerID) throws {
        guard let exit = history.unconsumed else { return }
        guard history.attempts >= 0 else { throw Problem("Invalid restart count") }
        let earliest = history.window?.earliest ?? Date.distantPast
        let remaining = history.window?.remaining ?? (Int.max - history.attempts)
        guard
            try change(
                """
                INSERT INTO retry_windows(container_id,generation,earliest,remaining,attempts)
                VALUES(?,?,?,?,?)
                """,
                [
                    id.description, exit.generation.uuidString, String(earliest.timeIntervalSince1970),
                    String(remaining), String(history.attempts),
                ]
            ) == 1
        else { throw Problem("Exit already recorded") }
    }

    fileprivate func postponeRetryWindow(
        _ next: RestartHistory,
        replacing prior: RestartHistory,
        for id: ContainerID
    ) throws {
        guard let exit = prior.unconsumed, next.unconsumed == exit,
            let window = next.window, prior.attempts == next.attempts,
            window.earliest >= (prior.window?.earliest ?? .distantPast),
            try change(
                """
                UPDATE retry_windows SET earliest=?
                WHERE container_id=? AND generation=? AND attempts=? AND remaining=? AND earliest=?
                """,
                [
                    String(window.earliest.timeIntervalSince1970), id.description, exit.generation.uuidString,
                    String(prior.attempts), String(window.remaining),
                    String((prior.window?.earliest ?? .distantPast).timeIntervalSince1970),
                ]
            ) == 1
        else { throw Problem("Retry preparation superseded") }
    }

    fileprivate func checkRetryWindow(_ claim: LaunchClaim, history: RestartHistory, at now: Date) throws {
        guard claim.reason.kind == "retry" else { return }
        guard
            try change(
                """
                UPDATE retry_windows SET remaining=remaining-1
                WHERE container_id=? AND generation=? AND attempts=? AND earliest<=? AND remaining>0
                """,
                [
                    claim.record.id.description, claim.reason.source, String(history.attempts),
                    String(now.timeIntervalSince1970),
                ]
            ) == 1
        else { throw Problem("Retry is too early, expired or exhausted") }
    }

    fileprivate func observedDelivery(_ claim: LaunchClaim) throws -> [[String]] {
        try select(
            """
            SELECT state FROM launch_deliveries
            WHERE attempt=? AND container_id=? AND project_id=? AND service=? AND reason=? AND source=?
            """,
            [
                claim.attempt.uuidString, claim.record.id.description, claim.project.description,
                claim.owner.service, claim.reason.kind, claim.reason.source,
            ]
        )
    }
}

extension Intent {
    /// A consumed exit can belong to an older VM. Only the generation
    /// controlling the next transition is required to be the current one.
    @discardableResult
    func verifiedHistory() throws -> RestartHistory {
        let value = history ?? RestartHistory()
        guard value.attempts >= 0 else { throw Problem("Invalid restart count") }
        if let window = value.window {
            guard (Date.distantPast...Date.distantFuture).contains(window.earliest), window.remaining >= 0
            else { throw Problem("Invalid retry window") }
        }
        if let generation = value.dispatched ?? value.unconsumed?.generation {
            guard generation == launchGeneration else { throw Problem("Restart generation changed") }
        }
        if case .requested(let request) = restart, let head, head.operation != request {
            throw Problem("Restart request no longer owns the command head")
        }
        if case .dispatched(let attempt) = restart {
            guard attempt == launchGeneration else { throw Problem("Restart intent changed generation") }
        }
        return value
    }
}


extension ContainerFiles {
    private func restartOwner(
        in rows: Records,
        id: ContainerID,
        for use: Records.RetryRead = .execution
    ) throws -> Intent {
        guard let intent = try rows.get(index), intent.id == id, !intent.deleting else {
            throw Problem("Restart owner changed: \(service)")
        }
        try rows.verifyRetryWindow(of: intent, for: use)
        return intent
    }

    func restartHistory(_ id: ContainerID) throws -> RestartHistory {
        try db.read { try restartOwner(in: $0, id: id, for: .history).history ?? RestartHistory() }
    }

    func updateRestart(_ edit: RestartEdit) throws {
        try db.update { rows in
            var intent = try restartOwner(in: rows, id: edit.target)
            guard intent.pendingCreation != true, !intent.manuallyStopped else {
                throw Problem("Restart superseded: \(service)")
            }
            let prior = try intent.verifiedHistory()
            let next = try edit.applying(to: prior)
            if next.window != prior.window {
                try rows.postponeRetryWindow(next, replacing: prior, for: intent.id)
            }
            intent.history = next
            try rows.put(index, intent)
        }
    }


    func restartIntent(_ id: ContainerID) throws -> RestartIntent? {
        try db.read { rows in
            guard let intent = try rows.get(index), intent.id == id else {
                throw Problem("Restart owner changed: \(service)")
            }
            // A retired disk is only eligible for cleanup, never a restart.
            guard !intent.deleting else { return nil }
            try intent.verifiedHistory()
            return intent.restart
        }
    }

    /// A foreground follower cannot infer a clean end from the absence of
    /// pending work when a replacement stopped the guest but never launched.
    func failedBeforeReplacement(_ id: ContainerID) throws -> Bool {
        try db.read { rows in
            guard let current = try rows.get(index), current.id == id, let head = current.head else {
                return false
            }
            return try !rows.select(
                """
                SELECT 1 FROM request_members m JOIN requests r ON r.id=m.request
                WHERE m.candidate=? AND m.service=? AND m.original=? AND m.disk=m.original
                  AND r.action='restart' AND m.outcome='failed'
                  AND NOT EXISTS (
                    SELECT 1 FROM launch_deliveries d WHERE d.container_id=m.disk
                      AND d.reason='restart' AND d.source=m.candidate AND d.state!='unsent'
                  )
                """,
                [head.operation.description, service, id.description]
            ).isEmpty
        }
    }

    private func deliveryOwner(
        _ claim: LaunchClaim,
        in rows: Records
    ) throws -> (ProjectMembership, Intent, Operation?) {
        let record = claim.record
        guard claim.owner == Owner(project: project, service: service),
            let current = try membership(in: rows), current.id == claim.project
        else { throw Problem("Launch owner changed: \(service)") }

        try requireResolvedStops(for: [service], in: rows)
        let intent = try restartOwner(in: rows, id: record.id)
        guard intent.manuallyStopped == record.manuallyStopped,
            intent.pendingCreation == record.pendingCreation
        else { throw Problem("Launch intent changed: \(service)") }
        try rows.checkDisk(intent, project: current.id, service: service)
        if claim.reason.kind == "restart" {
            try rows.checkRestartRequest(
                intent,
                source: claim.reason.source,
                service: service,
                project: project,
                membership: current
            )
        }

        if let tx = claim.transaction {
            let key = try operationKey(tx, in: rows)
            guard let operation = try rows.get(key), operation.change.id == tx,
                operation.change.project == project, !operation.committed
            else { throw Problem("Launch transaction closed") }
            try rows.checkOperation(operation, key: key.name, project: current.id)
            try claim.validateCandidate(operation.intent)
            if let spec = operation.intent {
                let snapshot = try rows.candidateStatus(operation, intent: spec)
                let target = CandidateMember(service, record.id)
                guard snapshot.enables(.container(tx, target)),
                    let member = snapshot.status.members[service], member.enrolled,
                    member.attachment == claim.allocation,
                    operation.launchRevisions?[service] == intent.commandRevision,
                    spec.operation == nil || intent.head?.operation == tx
                else { throw Problem("Launch prerequisites changed before reservation") }
                try rows.checkLaunchRequest(spec, tx: tx, target: target, membership: current)
            }
            return (current, intent, operation)
        }
        return (current, intent, nil)
    }

    func reserveLaunch(_ claim: LaunchClaim) throws -> RestartHistory? {
        let record = claim.record
        return try db.commit { rows in
            let (current, owner, _) = try deliveryOwner(claim, in: rows)
            var intent = owner
            let write = try claim.resolve(
                membership: current,
                history: intent.history ?? RestartHistory(),
                demand: intent.restart
            )
            switch write {
            case .activate: break
            case .replace(let request, _):
                try rows.checkDependencies(of: record, from: .restart(request), in: current)
            case .history:
                try rows.checkDependencies(
                    of: record,
                    from: intent.priorDependencies,
                    in: current
                )
            }
            try claim.validateTime(at: reviewClock.now)
            try rows.checkRetryWindow(
                claim,
                history: intent.history ?? RestartHistory(),
                at: reviewClock.wallNow
            )
            guard
                try rows.change(
                    """
                    INSERT INTO launch_deliveries(attempt,project_id,service,container_id,revision,reason,source,
                        candidate,state,previous_generation)
                    SELECT ?,project_id,service,id,?,?,?,NULLIF(?,''),'reserved',NULLIF(?,'') FROM containers
                    WHERE id=? AND project_id=? AND service=?
                    """,
                    [
                        claim.attempt.uuidString, String(intent.commandRevision),
                        claim.reason.kind, claim.reason.source, claim.transaction?.description ?? "",
                        intent.launchGeneration?.uuidString ?? "",
                        record.id.description, current.id.description, service,
                    ]
                ) == 1
            else { throw Problem("Delivery already reserved") }
            try rows.bindDependencies(
                record.boot.spec.dependsOn,
                of: record.id,
                to: .vm(claim.attempt),
                in: current
            )
            switch write {
            case .activate(let transaction):
                let key = try operationKey(transaction, in: rows)
                guard var operation = try rows.get(key), operation.change.id == transaction,
                    !operation.committed, operation.replacement == nil,
                    operation.launchRevisions?[service] == intent.commandRevision,
                    operation.launchAttempts?[service] == nil,
                    operation.creating?[service] == record.id || operation.localTargets?[service] == record.id
                        || operation.participants?.contains(service) == true
                else { throw Problem("Missing or consumed activation for \(service)") }
                try rows.checkOperation(operation, key: key.name, project: current.id)
                var attempts = operation.launchAttempts ?? [:]
                attempts[service] = claim.attempt
                operation.launchAttempts = attempts
                try rows.put(key, operation)
                return nil
            case .replace(let request, let next):
                guard intent.restart == .requested(request), intent.pendingCreation != true
                else { throw Problem("Restart superseded: \(service)") }
                intent.restart = .dispatched(claim.attempt)
                intent.history = next
            case .history(let next):
                if claim.reason.kind == "replacement" {
                    guard case .dispatched(let previous) = intent.restart,
                        previous.uuidString == claim.reason.source, intent.restart == claim.priorDemand
                    else { throw Problem("Replacement source changed") }
                    intent.restart = nil
                }
                guard intent.pendingCreation != true, intent.restart == nil else {
                    throw Problem("Launch superseded: \(service)")
                }
                intent.history = next
            }
            intent.launchGeneration = claim.attempt
            try intent.verifiedHistory()
            try rows.put(index, intent)
            return intent.history
        } verify: { rows, _ in
            .compare(try rows.observedDelivery(claim), prior: [], next: [["reserved"]])
        }
    }

    func beginDelivery(_ claim: LaunchClaim) throws {
        try db.commit { rows in
            let (current, intent, operation) = try deliveryOwner(claim, in: rows)
            try claim.validateTime(at: reviewClock.now)
            try Task.checkCancellation()
            try rows.checkDependencies(of: claim.record, from: .vm(claim.attempt), in: current)
            try claim.checkReservation(
                in: current,
                activation: operation?.launchAttempts?[service],
                generation: intent.launchGeneration,
                history: intent.history,
                demand: intent.restart
            )
            guard
                try rows.change(
                    """
                    UPDATE launch_deliveries SET state='started'
                    WHERE container_id=? AND project_id=? AND service=? AND reason=? AND source=?
                        AND attempt=? AND revision=? AND coalesce(candidate,'')=? AND state='reserved'
                        AND absence_epoch IS NULL
                    """,
                    [
                        claim.record.id.description, current.id.description, service,
                        claim.reason.kind, claim.reason.source, claim.attempt.uuidString,
                        String(intent.commandRevision), claim.transaction?.description ?? "",
                    ]
                ) == 1
            else { throw Problem("Launch delivery superseded") }
        } verify: { rows, _ in
            .compare(try rows.observedDelivery(claim), prior: [["reserved"]], next: [["started"]])
        }
    }

    func closeUndelivered(_ claim: LaunchClaim) throws -> NonDelivery {
        try db.commit { rows in
            let closed = try rows.select(
                """
                UPDATE launch_deliveries SET state='unsent'
                WHERE container_id=? AND project_id=? AND service=? AND attempt=? AND state='reserved'
                    AND absence_epoch IS NULL
                    AND reason=? AND source=? AND coalesce(candidate,'')=?
                RETURNING revision,coalesce(previous_generation,'')
                """,
                [
                    claim.record.id.description, claim.project.description, service, claim.attempt.uuidString,
                    claim.reason.kind, claim.reason.source, claim.transaction?.description ?? "",
                ]
            )
            // A stale close may record its own evidence, never undo a stop,
            // another dispatch, an observed exit or an already resolved intent.
            guard let row = closed.first else { throw Problem("Launch reservation is no longer open") }
            guard let revision = UInt64(row[0]), claim.reason.kind != "activation",
                var intent = try rows.get(index), intent.id == claim.record.id, !intent.deleting,
                intent.commandRevision == revision, intent.launchGeneration == claim.attempt,
                intent.history?.dispatched == claim.attempt,
                try membership(in: rows)?.id == claim.project
            else { return .recorded }
            let previous = UUID(uuidString: row[1])
            guard row[1].isEmpty || previous != nil else { throw Problem("Invalid prior generation") }
            let prior = claim.priorHistory
            if claim.reason.kind == "restart" {
                guard intent.restart == .dispatched(claim.attempt), let request = intent.head?.operation,
                    claim.priorDemand == .requested(request)
                else { return .recorded }
                intent.restart = .requested(request)
            } else if claim.reason.kind == "retry" {
                let remaining = prior.window?.remaining ?? (Int.max - prior.attempts)
                guard intent.restart == nil, prior.unconsumed?.generation == previous, remaining > 0,
                    try rows.change(
                        """
                        UPDATE retry_windows SET remaining=remaining+1
                        WHERE container_id=? AND generation=? AND attempts=? AND remaining=?
                        """,
                        [
                            intent.id.description, claim.reason.source, String(prior.attempts),
                            String(remaining - 1),
                        ]
                    ) == 1
                else { throw Problem("Retry reservation changed") }
            } else if claim.reason.kind == "replacement" {
                guard intent.restart == nil, case .dispatched(let original) = claim.priorDemand,
                    original == prior.dispatched
                else { return .recorded }
                intent.restart = claim.priorDemand
            } else if intent.restart != nil {
                return .recorded
            }
            intent.history = prior
            intent.launchGeneration = previous
            try intent.verifiedHistory()
            try rows.put(index, intent)
            return .historyRestored
        } verify: { rows, _ in
            .compare(try rows.observedDelivery(claim), prior: [["reserved"]], next: [["unsent"]])
        }
    }

    func adoptReplacement(_ proof: RestartAdoption) throws {
        try db.update { rows in
            var intent = try restartOwner(in: rows, id: proof.container)
            guard proof.owner == Owner(project: project, service: service),
                let current = try membership(in: rows), current[service] == .assigned(intent.id),
                let head = intent.head, head.adoption == nil,
                intent.restart == .dispatched(proof.attempt), intent.launchGeneration == proof.attempt,
                intent.manuallyStopped == false, intent.pendingCreation != true,
                proof.exited
                    ? intent.history?.lastExit?.generation == proof.attempt
                    : intent.history?.dispatched == proof.attempt,
                try rows.select(
                    """
                    SELECT revision FROM launch_deliveries
                    WHERE project_id=? AND service=? AND container_id=? AND attempt=?
                        AND reason='restart' AND source=? AND state='started'
                    """,
                    [
                        current.id.description, service, intent.id.description, proof.attempt.uuidString,
                        head.operation.description,
                    ]
                ) == [[String(intent.commandRevision)]]
            else { throw Problem("Replacement ownership changed before adoption") }
            try rows.checkDisk(intent, project: current.id, service: service)
            if let candidate = try pendingOperations(in: rows).first(where: {
                $0.change.id == proof.candidate
            }) {
                guard !candidate.committed, candidate.localTargets?[service] == intent.id else {
                    throw Problem("Replacement already has a project decision")
                }
            }
            intent.head?.adoption = .init(
                decision: proof.decision,
                candidate: proof.candidate,
                attempt: proof.attempt
            )
            intent.restart = nil
            try rows.put(index, intent)
        }
    }

    /// A missing name or a creation reservation is not a replacement.
    /// Only an assigned successor, independently verified in this transaction,
    /// can retire the still-undispatched target of the original command.
    func supersedeIfReplaced(_ settlement: RestartSettlement) throws -> Bool {
        guard case .requested(let source) = settlement.expected else { return false }
        return try db.update { rows in
            var owner = try restartOwner(in: rows, id: settlement.target)
            guard owner.restart == settlement.expected, owner.head?.restartRequest != nil,
                let current = try membership(in: rows), current[service] == .assigned(owner.id),
                let request = try rows.originalRestart(
                    owner,
                    source: source.description,
                    service: service,
                    project: project,
                    incarnation: current.id
                ),
                try rows.select(
                    """
                    SELECT 1 FROM request_members m
                    WHERE request=? AND service=? AND outcome='pending'
                      AND NOT EXISTS (SELECT 1 FROM operation_participants WHERE container_id=m.disk)
                      AND NOT EXISTS (SELECT 1 FROM launch_deliveries
                                      WHERE container_id=m.disk AND reason='restart'
                                        AND source=m.candidate AND state<>'unsent')
                    """,
                    [request.id.uuidString, service]
                ) == [["1"]]
            else { return false }

            for (name, expected) in request.dependencies(for: service) {
                guard case .assigned(let id) = current[name], id != expected else { continue }
                let key = Key<Intent>(index.namespace, name)
                guard let successor = try rows.get(key), successor.id == id,
                    !successor.deleting, successor.pendingCreation != true
                else { continue }
                try rows.checkDisk(successor, project: current.id, service: name)
                try rows.supersedeRestart(owner, service: service)
                owner.restart = nil
                try rows.put(index, owner)
                return true
            }
            return false
        }
    }

    func settleRestart(_ settlement: RestartSettlement) throws {
        let id = settlement.target
        let expected = settlement.expected
        try db.update { records in
            var intent = try restartOwner(in: records, id: id)
            guard intent.restart == expected else {
                throw Problem("Restart owner changed: \(service)")
            }
            if case .requested = expected { try records.supersedeRestart(intent, service: service) }
            intent.restart = nil
            try records.put(index, intent)
        }
    }

    static func dispatchedServices(in home: URL, project: String) throws -> [String] {
        try Database(home: home).read { records in
            var result = [String]()
            let namespace = "containers/" + project
            for service in try records.keys(namespace) {
                let intent = try records.get(Key<Intent>(namespace, service))
                if case .dispatched = intent?.restart { result.append(service) }
            }
            return result
        }
    }
}


/// The deferred record survives the controller, but never the disk it owns.
/// Replay is restricted to the original container and VM attempt.
extension Records {
    func hasExitHandoff(_ id: String, owner: Owner?) -> Bool {
        guard let handoff = try? get(Key<ExitHandoff>("pending-exits", id)) else { return false }
        return handoff.owner == owner && handoff.key.name == id
    }
}


private struct ExitHandoff: Codable, Equatable {
    let owner: Owner
    let update: ExitUpdate

    var key: Key<Self> { Key("pending-exits", update.container.description) }
}


extension ContainerFiles {
    func saveExit(_ observed: ObservedExit) throws -> RestartHistory {
        try saveExit(observed.update, replacing: nil)
    }

    func saveExit(_ update: ExitUpdate, replacing expected: RestartHistory?) throws -> RestartHistory {
        try db.update { rows in
            if let expected {
                let current = try exitOwner(update, in: rows)
                guard try current.verifiedHistory() == expected else { throw Problem("Exit already saved") }
            }
            return try saveExit(update, in: rows)
        }
    }

    private func exitOwner(_ update: ExitUpdate, in rows: Records) throws -> Intent {
        let intent = try restartOwner(in: rows, id: update.container)
        guard intent.pendingCreation != true,
            intent.launchGeneration == update.exit.generation,
            let metadata = try rows.get(projectKey),
            try rows.membership(of: metadata, named: project)[service] == .assigned(intent.id)
        else { throw Problem("Exit owner changed: \(project)/\(service)") }
        try rows.checkDisk(intent, project: metadata.id, service: service)
        return intent
    }

    private func saveExit(_ update: ExitUpdate, in rows: Records) throws -> RestartHistory {
        var intent = try exitOwner(update, in: rows)
        let current = intent.history ?? RestartHistory()
        let next = try update.merging(with: current, manual: intent.manuallyStopped)
        if next != current {
            intent.history = next
            try rows.recordRetryWindow(next, for: intent.id)
            try rows.put(index, intent)
        }
        return next
    }

    func handoffExit(_ observed: ObservedExit) throws {
        let update = observed.update
        guard update.suppressRetry else { throw Problem("Pending shutdown cannot authorize a retry") }
        let entry = ExitHandoff(owner: Owner(project: project, service: service), update: update)
        try db.update { rows in
            let intent = try exitOwner(update, in: rows)
            _ = try update.merging(with: intent.history ?? RestartHistory(), manual: intent.manuallyStopped)
            if let prior = try rows.get(entry.key) {
                guard prior == entry else { throw Problem("Conflicting pending exit") }
            } else {
                try rows.put(entry.key, entry)
            }
        }
    }

    func resumeExitWrites(
        selecting services: Set<String>? = nil,
        onFailure: (String, Error) -> Void
    ) throws {
        let pending = try db.read { rows in
            try rows.select(
                """
                SELECT r.key,c.service FROM records r
                JOIN containers c ON c.id=r.container_id JOIN projects p ON p.id=c.project_id
                WHERE r.namespace='pending-exits' AND p.name=?
                """,
                [project]
            )
        }
        for row in pending where services?.contains(row[1]) != false {
            let files = try ContainerFiles(home: home, project: project, service: row[1])
            let key = Key<ExitHandoff>("pending-exits", row[0])
            do {
                try files.replayExit(key)
            } catch {
                onFailure(files.service, error)
            }
        }
    }

    private func replayExit(_ key: Key<ExitHandoff>) throws {
        try db.update { rows in
            guard let entry = try rows.get(key), entry.update.suppressRetry,
                entry.owner == Owner(project: project, service: service),
                entry.key.name == key.name
            else { throw Problem("Pending exit ownership changed") }
            _ = try saveExit(entry.update, in: rows)
            try rows.replace(key, matching: entry, with: nil)
        }
    }
}
