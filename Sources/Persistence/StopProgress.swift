import Domain
import Foundation
@_spi(Persistence) import Lifecycle

/// Confirmation must cover the exact physical targets of this deletion.
struct DeletionTargets {
    private var remaining: [String: ContainerID]

    init(_ targets: [String: ContainerID]) { remaining = targets }

    mutating func confirm(_ service: String, id: ContainerID) throws {
        guard remaining.removeValue(forKey: service) == id else {
            throw Problem("Stale or duplicate stop confirmation")
        }
    }

    func verify() throws {
        guard remaining.isEmpty else { throw Problem("Missing stop confirmation for deletion") }
    }
}


/// Retain the whole target set until every guest in the same stop is accounted for.
struct StopProgress: Codable, Equatable {
    private struct Target: Codable, Equatable {
        let group: TransactionID
        let id: ContainerID
        var deferredRequest: UUID?
        var confirmed = false
    }

    private var targets = [String: Target]()

    var isEmpty: Bool { targets.isEmpty }

    fileprivate var outstanding: [String: ContainerID] {
        targets.filter { !$0.value.confirmed }.mapValues(\.id)
    }

    fileprivate var deferred: [String: UUID] { targets.compactMapValues(\.deferredRequest) }

    fileprivate func validateDeferred(
        _ name: String,
        project: String,
        membership: ProjectMembership,
        in rows: Records
    ) throws -> Bool {
        guard let target = targets[name], let request = target.deferredRequest else { return false }
        guard !target.confirmed else { throw Problem("Unverified stop was confirmed") }
        try rows.checkDeferredStop(
            request,
            project: project,
            incarnation: membership.id,
            group: target.group,
            service: name,
            target: target.id
        )
        return true
    }

    func verified(against membership: ProjectMembership) throws -> VerifiedStops {
        let open = Set(targets.values.filter { !$0.confirmed }.map(\.group))
        guard targets.values.allSatisfy({ open.contains($0.group) }) else {
            throw Problem("Stop group has no outstanding target")
        }
        return try VerifiedStops(targets: targets.mapValues(\.id), membership: membership)
    }

    mutating func request(
        _ records: [String: ContainerID],
        group: TransactionID,
        deferred: [String: UUID] = [:]
    ) {
        for (name, id) in records {
            targets[name] = Target(group: group, id: id, deferredRequest: deferred[name])
        }
        prune()
    }

    fileprivate mutating func restore(_ name: String, id: ContainerID, request: UUID) throws -> TransactionID
    {
        guard let target = targets[name], target.id == id, target.deferredRequest == request else {
            throw Problem("Deferred stop superseded: \(name)")
        }
        targets[name]?.deferredRequest = nil
        return target.group
    }

    func pending(for record: Record) throws -> TransactionID? {
        guard let target = targets[record.service] else { return nil }
        guard target.id == record.id, record.manuallyStopped, target.deferredRequest == nil else {
            throw Problem("Stop owner changed")
        }
        return target.confirmed ? nil : target.group
    }

    func pendingGroup(for record: Record) -> SavedStops? {
        guard let target = targets[record.service], target.id == record.id,
            !target.confirmed, target.deferredRequest == nil
        else { return nil }
        let members = targets.values.filter { $0.group == target.group && !$0.confirmed }
        return SavedStops(group: target.group, members: Set(members.map(\.id)))
    }

    mutating func confirm(_ completion: StopCompletion) throws {
        let name = completion.owner.service
        guard let target = targets[name], target.id == completion.id, target.group == completion.group,
            target.deferredRequest == nil
        else {
            throw Problem("Stop confirmation no longer matches the request")
        }
        targets[name]?.confirmed = true
        prune()
    }

    mutating func supersede(_ service: String, id: ContainerID) throws {
        guard let target = targets[service] else { return }
        guard target.id == id, target.deferredRequest == nil else {
            throw Problem("Stop target changed: \(service)")
        }
        targets[service] = nil
        prune()
    }

    private mutating func prune() {
        let open = Set(targets.values.filter { !$0.confirmed }.map(\.group))
        targets = targets.filter { open.contains($0.value.group) }
    }
}


extension ContainerFiles {
    var stops: Key<StopProgress> { Key("stops", project) }

    func outstandingStops() throws -> [String: ContainerID] {
        try db.read { try stopInventory(in: $0)?.progress.outstanding ?? [:] }
    }

    func verifiedStops() throws -> VerifiedStops? {
        try db.read { try stopInventory(in: $0)?.verified }
    }

    /// Load the membership and the stop payload in the same transaction.
    /// Do not use an unverified group even to acknowledge or replace one member.
    func stopInventory(in rows: Records) throws -> (progress: StopProgress, verified: VerifiedStops)? {
        guard let progress = try rows.get(stops) else { return nil }
        guard let metadata = try rows.get(projectKey),
            try rows.select("SELECT project_id FROM records WHERE namespace='stops' AND key=?", [project])
                == [[metadata.id.description]]
        else { throw Problem("Missing stop owner for \(project)") }

        let membership = try rows.membership(of: metadata, named: project)
        let verified = try progress.verified(against: membership)
        for (name, id) in verified.targets {
            if try progress.validateDeferred(name, project: project, membership: membership, in: rows) {
                continue
            }
            let key = Key<Intent>(index.namespace, name)
            guard let intent = try rows.get(key), intent.id == id, intent.manuallyStopped,
                !intent.deleting, intent.pendingCreation != true
            else { throw Problem("Invalid stop target: \(project)/\(name)") }
            try rows.checkDisk(intent, project: metadata.id, service: name)
        }
        return (progress, verified)
    }

    /// An isolated assignment reserves the next stop before its command
    /// history can be read. Do not admit another launch or removal over it.
    func requireResolvedStops(for names: Set<String>, in rows: Records) throws {
        guard let progress = try rows.get(stops) else { return }
        guard names.isDisjoint(with: progress.deferred.keys) else {
            throw Problem("Stop awaiting verified storage in \(project)")
        }
    }

    /// Verify the physical files outside the write transaction. Then match
    /// the original request, group, assignment and unchanged intent again.
    func resumeDeferredStops(
        selecting services: Set<String>? = nil,
        onFailure: (String, Error) -> Void
    ) throws {
        let deferred = try db.read { try $0.get(stops)?.deferred ?? [:] }
        for (name, request) in deferred where services?.contains(name) != false {
            do {
                let file = try ContainerFiles(home: home, project: project, service: name)
                guard let prior = try db.read({ try $0.get(file.index) }),
                    case .available(let record) = try file.inspect(), record.id == prior.id
                else { throw Problem("Unverified stop target: \(name)") }
                try db.update { rows in
                    guard var progress = try stopInventory(in: rows)?.progress,
                        var intent = try rows.get(file.index), intent == prior,
                        !intent.deleting, intent.pendingCreation != true,
                        let metadata = try rows.get(projectKey)
                    else { throw Problem("Stop target changed: \(name)") }
                    let group = try progress.restore(name, id: record.id, request: request)
                    try rows.checkDisk(intent, project: metadata.id, service: name)
                    try rows.supersedeRestart(intent, service: name)
                    try intent.requestStop(group)
                    try rows.saveManualState(intent, at: file.index)
                    try rows.saveEvidence(stops, progress)
                }
            } catch { onFailure(name, error) }
        }
    }

    /// The controller may still be waiting for the activation decision.
    /// Resolve membership and save the stop in the same transaction.
    func acceptStop(_ submission: consuming StopSubmission) throws -> SavedStops {
        try writeStop(
            submission.targets,
            including: submission.unavailable,
            request: submission.request,
            order: submission.order
        )
    }

    func resumeStop(_ recovery: StopRecovery) throws -> SavedStops {
        guard recovery.record.service == service else { throw Problem("Foreign stop replay") }
        return try writeStop(
            [recovery.record],
            including: nil,
            request: nil,
            order: recovery.order,
            recovering: recovery.attempt
        )
    }

    private func writeStop(
        _ targets: [Record],
        including unavailable: VerifiedStops?,
        request: OperationRequest?,
        order: StopOrder,
        recovering attempt: UUID? = nil
    ) throws -> SavedStops {
        let group = order.group
        guard !targets.isEmpty || unavailable != nil || request != nil else {
            return SavedStops(group: group, members: [])
        }
        let result = try db.commit { records in
            let prior = try stopInventory(in: records)?.progress
            var progress = prior ?? StopProgress()
            guard let metadata = try records.get(projectKey) else { throw Problem("Missing stop project") }
            let membership = try records.membership(of: metadata, named: project)
            var accepted = [String: ContainerID]()
            var deferred = [String: UUID]()
            var reservations = [String: ContainerID]()
            if let request {
                guard request.expires > Date() else { throw StopAdmissionExpired() }
                guard request.action == .stop, request.incarnation == membership.id else {
                    throw StopSuperseded()
                }
                for (name, revision) in request.expectedRevisions {
                    let key = Key<Intent>(index.namespace, name)
                    if case .available(let current) = try records.inspect(key) {
                        guard request.targets[name] == .some(current.id), current.commandRevision == revision
                        else { throw StopSuperseded() }
                    }
                }
                for (name, original) in request.targets {
                    guard case .reserved(let tx, let id) = membership[name] else { continue }
                    guard original == id, let operation = try projectOperation(in: records),
                        operation.change.id == tx, operation.intent?.action == .up,
                        operation.creating?[name] == id
                    else { throw Problem("Stop reservation changed") }
                    try beginWithdrawal(tx, in: records)
                    reservations[name] = id
                }
            }
            for target in targets {
                let key = Key<Intent>(index.namespace, target.service)
                guard var intent = try records.get(key), intent.id == target.id, !intent.deleting else {
                    throw Problem("Stop target changed: \(target.service)")
                }
                if intent.pendingCreation == true {
                    guard target.pendingCreation == true else { throw Problem("Unconfirmed stop owner") }
                    continue
                }
                guard membership[target.service] == .assigned(target.id) else {
                    throw Problem("Stop assignment changed: \(target.service)")
                }
                try records.checkDisk(intent, project: metadata.id, service: target.service)
                if case .admitted(_, let revisions) = order, let expected = revisions[target.service],
                    intent.commandRevision != expected
                {
                    throw StopSuperseded()
                }
                if let attempt {
                    guard target.service == service, intent.launchGeneration == attempt else {
                        throw Problem("Stop generation changed: \(service)")
                    }
                    let started = try records.select(
                        """
                        SELECT revision FROM launch_deliveries
                        WHERE attempt=? AND project_id=? AND service=? AND container_id=? AND state='started'
                        """,
                        [attempt.uuidString, metadata.id.description, service, target.id.description]
                    )
                    guard started.count == 1 else { throw Problem("Unverified live stop: \(service)") }
                    // A replacement can advance the head without replacing the VM.
                    // With no admission snapshot only the original launch proves the head.
                    if case .admitted(_, let revisions) = order, revisions[service] == nil,
                        started != [[String(intent.commandRevision)]]
                    {
                        throw Problem("Live stop superseded: \(service)")
                    }
                }
                let priorIntent = intent
                try records.supersedeRestart(intent, service: target.service)
                switch order {
                case .admitted: try intent.requestStop(group)
                case .removal:
                    // Removal advanced this head at acceptance. Reuse it only
                    // for its own disk, never for a later command.
                    guard intent.head?.operation == group else { throw Problem("Removal stop superseded") }
                    intent.applyStop()
                }
                try records.saveManualState(intent, at: key)
                if case .admitted = order {
                    try Migration.recordStop(
                        project: project,
                        service: target.service,
                        prior: priorIntent,
                        stopped: intent,
                        in: records
                    )
                }
                accepted[target.service] = target.id
            }

            // A damaged configuration may prevent creating a Controller.
            // Persist only independently verified assignments. They remain
            // unconfirmed even after the live members have all stopped.
            if let unavailable {
                guard unavailable.project == membership.id else { throw Problem("Stop project changed") }
                for (name, id) in unavailable.targets {
                    guard accepted[name] == nil, membership[name] == .assigned(id) else {
                        throw Problem("Stop assignment changed: \(name)")
                    }
                    let key = Key<Intent>(index.namespace, name)
                    guard case .available(var intent) = try records.inspect(key),
                        intent.id == id, !intent.deleting, intent.pendingCreation != true
                    else {
                        // The binding still identifies the target. Keep its
                        // order without manufacturing a replacement Intent.
                        if let request {
                            accepted[name] = id
                            deferred[name] = request.id
                        }
                        continue
                    }
                    try records.checkDisk(intent, project: metadata.id, service: name)
                    let priorIntent = intent
                    try records.supersedeRestart(intent, service: name)
                    try intent.requestStop(group)
                    try records.saveManualState(intent, at: key)
                    try Migration.recordStop(
                        project: project,
                        service: name,
                        prior: priorIntent,
                        stopped: intent,
                        in: records
                    )
                    accepted[name] = id
                }
            }

            if !accepted.isEmpty || !reservations.isEmpty {
                if let request { try self.admit(request, in: records) }
                try records.bindStop(request?.id, group: group, project: project, targets: accepted)
                if let request {
                    try records.bindWithdrawalStops(request.id, group: group, targets: reservations)
                }
            }
            if !accepted.isEmpty {
                progress.request(accepted, group: group, deferred: deferred)
                try records.saveEvidence(stops, progress)
            }
            let members = Set(accepted.values).union(reservations.values)
            return (accepted: members, prior: prior, next: progress.isEmpty ? nil : progress)
        } verify: { rows, witness in
            if let request, !witness.accepted.isEmpty,
                try rows.select("SELECT id FROM requests WHERE id=?", [request.id.uuidString]).isEmpty
            {
                return .notApplied
            }
            let current = try stopInventory(in: rows)?.progress
            return .compare(current, prior: witness.prior, next: witness.next)
        }
        return SavedStops(group: group, members: result.accepted)
    }

    func authorizesReturn(_ record: Record, group: TransactionID) throws -> Bool {
        try db.read { rows in
            guard let intent = try rows.get(index), intent.id == record.id, intent.manuallyStopped else {
                return false
            }
            return intent.head?.operation == group && !intent.deleting
        }
    }

    func pendingStop(for record: Record) throws -> TransactionID? {
        try db.read { try stopInventory(in: $0)?.progress.pending(for: record) }
    }

    func pendingStopGroup(for record: Record) throws -> SavedStops? {
        guard record.service == service else { throw Problem("Foreign stop target") }
        return try db.read { rows in
            guard let saved = try stopInventory(in: rows)?.progress.pendingGroup(for: record),
                let intent = try rows.get(index), intent.id == record.id, intent.manuallyStopped
            else { return nil }
            // A speculative successor owns its own head, not completion of
            // the older stop. Its commit supersedes that group atomically.
            if intent.head?.operation != saved.group {
                guard intent.head?.priorAllocationRevision != nil,
                    try pendingOperations(in: rows).allSatisfy({ $0.permits([service]) })
                else { return nil }
            }
            return saved
        }
    }

    /// Admission revokes prior commands as one group. A network preparation
    /// failure may still withdraw the removal before any VM is stopped.
    func acceptRemovalHeads(
        _ targets: [String: ContainerID],
        group: TransactionID,
        metadata: ProjectMetadata,
        in rows: Records
    ) throws {
        let membership = try rows.membership(of: metadata, named: project)
        let owners = try removalOwners(targets, membership: membership, in: rows)
        var changes = [String: Intent]()
        for (name, var current) in owners {
            try rows.supersedeRestart(current, service: name)
            try current.advanceHead(to: group, staging: true)
            current.restart = nil
            changes[name] = current
        }
        do {
            for (name, update) in changes {
                try rows.put(Key<Intent>(index.namespace, name), update)
            }
        } catch {
            let attempts = owners.values.compactMap { owner in
                owner.launchGeneration.map { (owner.id, $0) }
            }
            throw RemovalIntakeFailure(
                error,
                group: group,
                revisions: owners.mapValues(\.commandRevision),
                attempts: Dictionary(uniqueKeysWithValues: attempts)
            )
        }
    }

    /// Preparation is reversible. Once one member starts stopping, the
    /// entire selection must be recoverable even if no sibling runs again.
    func activateRemovalStop(_ request: RemovalStopRequest) throws -> SavedStops {
        let target = request.target
        let transaction = request.transaction
        // No emergency stop is authorized until all identities are proven.
        // Keep that same evidence through COMMIT and its independent readback.
        var verified: Set<ContainerID>?
        do {
            let result = try db.commit { rows in
                let prior = try stopInventory(in: rows)?.progress
                let owners = try preparedRemovalOwners(target, transaction: transaction, in: rows)
                let accepted = owners.mapValues(\.id)
                let members = Set(accepted.values)
                if let saved = prior?.pendingGroup(for: target), saved.group == transaction {
                    guard saved.members == members, owners.values.allSatisfy(\.manuallyStopped)
                    else { throw Problem("Incomplete removal stop") }
                    return (prior, prior, saved)
                }

                verified = members
                var progress = prior ?? StopProgress()
                progress.request(accepted, group: transaction)
                try rows.bindStop(nil, group: transaction, project: project, targets: accepted)
                for (name, var owner) in owners {
                    owner.applyStop()
                    try rows.saveManualState(owner, at: Key<Intent>(index.namespace, name))
                }
                try rows.saveEvidence(stops, progress)
                return (prior, Optional(progress), SavedStops(group: transaction, members: members))
            } verify: { rows, witness in
                .compare(try stopInventory(in: rows)?.progress, prior: witness.0, next: witness.1)
            }
            return result.2
        } catch {
            guard let verified else { throw error }
            throw RemovalStopWriteFailure(error, targets: verified)
        }
    }

    private func preparedRemovalOwners(
        _ target: Record,
        transaction: TransactionID,
        in rows: Records
    ) throws -> [String: Intent] {
        let key = try operationKey(transaction, in: rows)
        guard let operation = try rows.get(key), let intent = operation.intent,
            intent.action == .down, operation.deleting[service] == target.id,
            target.service == service, let membership = try membership(in: rows)
        else { throw Problem("Removal command superseded: \(service)") }
        try rows.checkOperation(operation, key: key.name, project: membership.id)
        let candidate = try rows.candidateStatus(operation, intent: intent)
        guard candidate.decision == .open, candidate.status.prepared != nil else {
            throw Problem("Removal no longer prepared")
        }

        let owners = try removalOwners(operation.deleting, membership: membership, in: rows)
        guard owners[service]?.id == target.id,
            owners.values.allSatisfy({ $0.head?.operation == transaction })
        else { throw Problem("Removal stop superseded") }
        return owners
    }

    private func removalOwners(
        _ targets: [String: ContainerID],
        membership: ProjectMembership,
        in rows: Records
    ) throws -> [String: Intent] {
        var owners = [String: Intent]()
        for (name, id) in targets {
            let key = Key<Intent>(index.namespace, name)
            guard let owner = try rows.get(key), owner.id == id else {
                throw Problem("Removal assignment changed: \(name)")
            }
            if owner.pendingCreation == true || owner.deleting { continue }
            guard membership[name] == .assigned(id) else { throw Problem("Removal assignment changed") }
            try rows.checkDisk(owner, project: membership.id, service: name)
            owners[name] = owner
        }
        return owners
    }

    func observedStop(_ completion: StopCompletion, request: UUID) throws -> Bool {
        guard completion.owner == Owner(project: project, service: service) else { return false }
        return try db.read { rows in
            guard let intent = try rows.get(index), intent.id == completion.id, intent.manuallyStopped,
                !intent.deleting, intent.head?.operation == completion.group
            else { return false }
            return try rows.observedStop(completion, request: request)
        }
    }

    func confirmStop(_ completion: StopCompletion) throws {
        guard completion.owner == Owner(project: project, service: service) else {
            throw Problem("Stop confirmation belongs to another owner")
        }
        try db.update { rows in
            guard var progress = try stopInventory(in: rows)?.progress else { return }
            try progress.confirm(completion)
            try rows.saveEvidence(stops, progress.isEmpty ? nil : progress)
            try rows.observeStoppedVM(completion)
        }
    }

    func supersedeStops(_ targets: [String: ContainerID], in rows: Records) throws {
        for (name, target) in targets {
            try rows.supersedeStopResult(project: project, name: name, target: target)
        }
        guard !targets.isEmpty, var progress = try stopInventory(in: rows)?.progress else { return }
        for (name, id) in targets { try progress.supersede(name, id: id) }
        try rows.saveEvidence(stops, progress.isEmpty ? nil : progress)
    }
}


extension Intent {
    fileprivate mutating func requestStop(_ group: TransactionID) throws {
        try advanceHead(to: group)
        applyStop()
    }

    fileprivate mutating func applyStop() {
        head?.priorAllocationRevision = nil
        history?.cancel()
        resetAllocation()
        manuallyStopped = true
        restart = nil
    }
}
