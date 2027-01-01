import Domain
import Foundation
import Lifecycle
import NetworkAPI
import SpecRules

struct ProjectMetadata: Codable, Equatable {
    var state = Declaration()
    var inventory: ProjectInventory?
    var id: ProjectID { state.id }
    var lastCommit: TransactionID?
    var retiring = false
}

struct ProjectInventory: Codable, Equatable {
    var containers: [String: ContainerID]
    var reservations: NetworkReservations
}

struct Operation: Codable, ProjectOperation {
    var intent: ProjectIntent?
    var requestID: UUID? { intent?.operation }
    var origin: CandidateOrigin {
        if let requestID { return .request(requestID) }
        if intent != nil { return .queue }
        return .untracked
    }

    var launchRevisions: [String: UInt64]?
    var launchAttempts: [String: UUID]?
    var publishedAttempts: [String: UUID]?
    var replacement: RestartOperation?
    var localTargets: [String: ContainerID]?
    var creating: [String: ContainerID]?
    var participants: Set<String>?

    func permits(_ services: Set<String>) -> Bool {
        guard let participants, !participants.isEmpty, !change.retireProject else { return false }
        return participants.isDisjoint(with: services)
    }

    var canRetryConfirmation: Bool { decisionAttempts?.exhausted != true }

    var decisionAttempts: RecoveryAttempts?
    var change: NetworkChange
    let deleting: [String: ContainerID]
    var committed = false
    var inheritedReturns: [Owner: NetworkRelease]?
    var foreground: [String: ContainerID]?

    func resolution(in network: NetworkSnapshot?) throws -> RecoveryPlanner.ProjectDecision {
        try RecoveryPlanner.project(
            change,
            committed: committed,
            removing: deleting,
            foreground: foreground ?? [:],
            network: network
        )
    }
}


extension ContainerFiles {
    private func candidate(
        _ transaction: TransactionID,
        in rows: Records
    ) throws -> (Key<Operation>, Operation, CandidateSnapshot) {
        let key = try operationKey(transaction, in: rows)
        guard let operation = try rows.get(key), operation.change.project == project,
            operation.change.id == transaction,
            let identity = operation.change.desired?.id, let intent = operation.intent
        else { throw UnknownDecision(transaction: transaction) }
        try rows.checkOperation(operation, key: key.name, project: identity)
        return (key, operation, try rows.candidateStatus(operation, intent: intent))
    }

    func checkWithdrawal(_ transaction: TransactionID, owner: Owner) throws {
        try db.read { rows in
            let key = try operationKey(transaction, in: rows)
            guard owner.project == project, let operation = try rows.get(key),
                operation.change.id == transaction, operation.change.project == project,
                !operation.committed, let identity = operation.change.desired?.id
            else { throw UnknownDecision(transaction: transaction) }
            try rows.checkOperation(operation, key: key.name, project: identity)
            guard let intent = operation.intent else { return }
            guard intent.members[owner.service] != nil else { throw Problem("Unrelated withdrawal") }
            let decision = try rows.select(
                "SELECT withdrawing FROM operations WHERE id=? AND committed=0",
                [transaction.description]
            )
            if decision == [["1"]] { return }
            let current = try rows.candidateStatus(operation, intent: intent)
            guard current.status.members[owner.service]?.needsSettlement == true else {
                throw Problem("No withdrawal decision for \(owner.service)")
            }
        }
    }

    func beginWithdrawal(_ permit: borrowing WithdrawalPermit, failure: String?) throws {
        try db.update { rows in
            let key = try operationKey(permit.transaction, in: rows)
            guard let op = try rows.get(key), let id = op.change.desired?.id else {
                throw UnknownDecision(transaction: permit.transaction)
            }
            try permit.check(project: project, identity: id, intent: op.intent)
            try beginWithdrawal(permit.transaction, failure: failure, in: rows)
        }
    }

    func beginWithdrawal(_ transaction: TransactionID, failure: String? = nil) throws {
        try db.update { try beginWithdrawal(transaction, failure: failure, in: $0) }
    }

    func beginWithdrawal(_ transaction: TransactionID, failure: String? = nil, in rows: Records) throws {
        let key = try operationKey(transaction, in: rows)
        guard let op = try rows.get(key), op.change.id == transaction, op.change.project == project,
            !op.committed, let owner = op.change.desired?.id
        else { throw UnknownDecision(transaction: transaction) }
        try rows.checkOperation(op, key: key.name, project: owner)
        // Unversioned imported operations have no live declarations to revoke.
        guard op.intent != nil else { return }
        // A prior withdrawal can have transferred creation records already.
        // Recheck the durable decision before asking for live member evidence.
        let phase = try rows.select(
            "SELECT withdrawing FROM operations WHERE id=? AND committed=0",
            [transaction.description]
        )
        if phase == [["1"]] { return }
        let current = try candidate(transaction, in: rows).2
        guard current.decision == .open,
            try rows.change(
                """
                UPDATE operations SET withdrawing=1
                WHERE id=? AND committed=0 AND withdrawing=0 AND resource_revision=?
                """,
                [transaction.description, String(current.status.revision)]
            ) == 1
        else { throw UnknownDecision(transaction: transaction) }
        if let failure, let request = op.intent?.operation {
            try rows.change(
                """
                UPDATE request_members SET detail=? WHERE request=? AND candidate=? AND outcome IS NULL
                """,
                [failure, request.uuidString, transaction.description]
            )
        }
    }

    func observeService(
        _ target: CandidateMember,
        candidate id: TransactionID,
        request: UUID?
    ) throws -> ServiceObservation {
        try db.read { rows in
            let key = try operationKey(id, in: rows)
            if let operation = try rows.get(key), operation.change.id == id {
                let current = try candidate(id, in: rows).2
                guard current.intent.operation == request,
                    operation.localTargets == [target.name: target.id],
                    let status = current.status.members[target.name], status.target == target
                else { throw Problem("Service candidate changed") }
                return .active(replaced: status.replaced)
            }
            guard let request else { return .detached }
            guard try rows.hasMatchingReceipts(request) else {
                throw Problem("Missing service completion evidence")
            }
            let receipt = try rows.select(
                """
                SELECT coalesce(m.outcome,'') FROM request_members m JOIN requests r ON m.request=r.id
                WHERE r.id=? AND r.project=? AND r.action IN ('start','restart')
                    AND m.candidate=? AND m.service=? AND m.original=m.disk AND m.disk=?
                """,
                [request.uuidString, project, id.description, target.name, target.id.description]
            )
            switch receipt {
            case [["achieved"]]: return .achieved
            case [["pending"]]: return .pending
            case [["failed"]], [["superseded"]]: return .failed
            default: throw Problem("Unverified service observation")
            }
        }
    }

    func candidate(_ transaction: TransactionID) throws -> CandidateSnapshot {
        try db.read { try candidate(transaction, in: $0).2 }
    }

    func resolveImages(
        _ images: [String: BootConfig],
        against snapshot: CandidateSnapshot
    ) throws -> ProjectIntent {
        try db.update { rows in
            let (key, stored, current) = try candidate(snapshot.request.id, in: rows)
            guard current == snapshot, current.decision == .open,
                current.status.revision == 0, current.status.prepared == nil,
                let id = current.intent.operation
            else { throw Problem("Image resolution superseded") }
            let resolved = try current.intent.resolving(images)
            try rows.checkImageSources(resolved, request: id)
            var updated = stored
            updated.intent = resolved
            try rows.put(key, updated)
            return resolved
        }
    }

    func verifiedImageReads(_ transaction: TransactionID, request: UUID) throws -> Bool {
        try db.read { rows in
            let snapshot = try candidate(transaction, in: rows).2
            guard snapshot.decision == .open, snapshot.intent.operation == request,
                snapshot.intent.action == .up, !snapshot.intent.needsImages
            else { return false }
            for (name, spec) in snapshot.intent.members where spec.demand == .create {
                guard let member = snapshot.status.members[name] else { return false }
                if member.materialized { continue }
                let key = Key<StagedDisk>(StagedDisk.namespace, member.target.id.description)
                guard let stage = try rows.get(key), stage.id == member.target.id,
                    stage.operation == transaction, stage.configuration != nil, stage.disk != nil
                else { return false }
            }
            return true
        }
    }

    func record(
        _ observation: ResourceObservation,
        from writer: CandidateWriter,
        against snapshot: CandidateSnapshot
    ) throws {
        guard case .disk(let target, _) = observation else {
            return try writer.withRegistration {
                try record(observation, from: writer, against: snapshot, physical: nil)
            }
        }
        try DiskExclusion.withLock(target.id) {
            let file = try ContainerFiles(home: home, project: project, service: target.name)
            guard let record = try file.load(), record.id == target.id else {
                throw Problem("Disk observation owner changed")
            }
            let folder = root.appendingPathComponent(target.id.description)
            let physical = try StorageIdentity(in: folder)
            try writer.withRegistration {
                try self.record(observation, from: writer, against: snapshot, physical: physical)
            }
        }
    }

    private func record(
        _ observation: ResourceObservation,
        from writer: CandidateWriter,
        against snapshot: CandidateSnapshot,
        physical: StorageIdentity?
    ) throws {
        try db.update { rows in
            let (key, stored, current) = try candidate(snapshot.request.id, in: rows)
            var update = stored
            var expected = snapshot.request
            if case .network(let order, _) = observation {
                // Binding to the networkd instance precedes dispatch of prepare.
                expected.instance = current.request.instance
                update.change.order = order
            }
            guard writer.belongs(to: current.intent), current.decision == .open,
                snapshot.decision == .open, snapshot.intent == current.intent,
                expected == current.request,
                snapshot.status == current.status
                    || current.stillAuthorizes(writer.key, observed: snapshot)
            else {
                throw Problem("Resource declaration changed")
            }
            func owner(_ member: CandidateMember) throws -> Intent {
                let entry = Key<Intent>(index.namespace, member.name)
                guard let identity = current.request.desired?.id,
                    let intent = try rows.get(entry), intent.id == member.id
                else { throw Problem("Missing observation owner") }
                try rows.checkDisk(intent, project: identity, service: member.name)
                return intent
            }

            switch observation {
            case .container(let owner, .resident(let attempt)):
                try rows.checkAttempt(attempt, owner: owner, in: stored)
            case .container(let member, .replaced(let proof)):
                let intent = try owner(member)
                guard intent.restart == .requested(current.request.id),
                    intent.launchGeneration == proof.generation
                else { throw Problem("Replacement stop changed") }
            case .container(let member, .stopped):
                let intent = try owner(member)
                guard stored.deleting[member.name] == member.id,
                    intent.pendingCreation == true
                        || (intent.manuallyStopped && intent.head?.operation == current.request.id)
                else { throw Problem("Removal stop changed") }
            case .disk(let member, let proof):
                let intent = try owner(member)
                guard !intent.deleting, intent.storage == physical,
                    let membership = try membership(in: rows), membership.id == current.request.desired?.id
                else { throw Problem("Observed disk changed") }
                let checkpoint = try rows.get(LogCheckpoint.key(member.id))
                switch proof.result {
                case .materialized:
                    guard intent.pendingCreation == true, checkpoint == nil,
                        membership[member.name] == .reserved(current.request.id, member.id)
                    else { throw Problem("Materialization changed") }
                case .verified:
                    guard membership[member.name] == .assigned(member.id), checkpoint == nil else {
                        throw Problem("Verified disk changed")
                    }
                case .checkpointed(let revision):
                    guard membership[member.name] == .assigned(member.id), checkpoint?.revision == revision
                    else { throw Problem("Checkpoint changed") }
                }
            default: break
            }
            let next = try rows.record(observation, from: writer.key, in: current)
            if current.status.prepared == nil, current.intent.action == .up {
                let declarations = try current.intent.networkRequirements(in: project)
                update.change = update.change.planning(next.declaredAllocations(declarations))
            }
            if stored.change != update.change { try rows.put(key, update) }
        }
    }

    func previousLinks() throws -> [Link] {
        try db.read { try $0.get(index)?.links ?? [] }
    }

    func reservations(validating services: Set<String>? = nil) throws -> NetworkReservations {
        try NetworkReservationStore(self).load(validating: services)
    }

    func checkAdmission(stopped: ContainerID?) throws {
        guard
            try db.read({ rows in
                try rows.get(retirement) == nil
                    && pendingOperations(in: rows).allSatisfy {
                        if let local = $0.localTargets { return local[service] == nil }
                        return $0.permits([service])
                    }
            })
        else { throw Problem("Unfinished operation for \(project). Recovery required.") }
        try checkLogAccess(.launch, stopped: stopped)
    }

    var intake: any ProjectIntake { Registration(files: self) }

    private struct Registration: ProjectIntake {
        let files: ContainerFiles

        func beginStarts(
            _ intents: [ProjectIntent],
            registration: consuming CandidateIntake.Registration
        ) throws -> [NetworkChange] {
            try files.beginStarts(intents, submission: registration.request)
        }

        func begin(
            _ change: NetworkChange,
            intent: ProjectIntent,
            declaration: NetworkReservations?,
            registration: consuming CandidateIntake.Registration
        ) throws -> NetworkChange {
            guard intent.action == .up || intent.action == .down,
                !intent.members.isEmpty, change.subnets == declaration.map({ Set($0.subnets.values) })
            else { throw Problem("Invalid project declaration") }

            let creating = Set(intent.members.filter { $0.value.demand == .create }.keys)
            let deleting = intent.members.compactMapValues { $0.demand == .remove ? $0.prior : nil }
            return try files.register(
                change,
                creating: creating,
                deleting: deleting,
                declaration: declaration,
                replacement: nil,
                localTargets: nil,
                participants: change.retireProject ? nil : Set(intent.members.keys),
                intent: intent,
                submission: registration.request
            )
        }
    }

    func begin(
        _ change: NetworkChange,
        creating: Set<String> = [],
        deleting: [String: ContainerID],
        declaration: NetworkReservations?,
        localTargets: [String: ContainerID]? = nil,
        participants: Set<String>? = nil,
        intent: ProjectIntent? = nil,
        submission: OperationRequest? = nil
    ) throws -> NetworkChange {
        try register(
            change,
            creating: creating,
            deleting: deleting,
            declaration: declaration,
            replacement: nil,
            localTargets: localTargets,
            participants: participants,
            intent: intent,
            submission: submission
        )
    }

    func register(
        _ change: NetworkChange,
        creating: Set<String>,
        deleting: [String: ContainerID],
        declaration: NetworkReservations?,
        replacement: RestartOperation?,
        localTargets: [String: ContainerID]?,
        participants: Set<String>?,
        intent: ProjectIntent? = nil,
        submission: OperationRequest? = nil
    ) throws -> NetworkChange {
        let images = try ImageRemovalJournal.Intake.observe(submission, in: home)
        return try db.update { records in
            guard submission?.id == intent?.operation else { throw Problem("Candidate origin changed") }
            if let submission {
                let request = try submission.retaining(intent.map { [$0] } ?? [])
                try admit(request, members: intent, images: images, in: records)
            }
            let result = try register(
                change,
                creating: creating,
                deleting: deleting,
                declaration: declaration,
                replacement: replacement,
                localTargets: localTargets,
                participants: participants,
                intent: intent,
                in: records
            )
            if let submission { try records.requireLinkedTargets(submission.id) }
            return result
        }
    }

    func beginStarts(_ intents: [ProjectIntent], submission: OperationRequest?) throws -> [NetworkChange] {
        try registerServices(intents, replacement: nil, submission: submission)
    }

    func beginRestarts(_ registration: consuming RestartRegistration) throws -> [NetworkChange] {
        try registerServices(
            registration.intents,
            replacement: registration.expected,
            submission: registration.request
        )
    }

    /// One acceptance fixes every head. Each local decision owns exactly
    /// one of those heads and can publish without its siblings.
    private func registerServices(
        _ intents: [ProjectIntent],
        replacement: RestartOperation?,
        submission: OperationRequest?
    ) throws -> [NetworkChange] {
        try db.update { rows in
            guard !intents.isEmpty else { throw Problem("Empty service admission") }
            if let submission { try admit(submission.retaining(intents), in: rows) }
            var seen = Set<String>()
            var changes = [NetworkChange]()
            for intent in intents {
                guard intent.members.count == 1, let (name, member) = intent.members.first,
                    let id = member.prior, intent.order == [name], seen.insert(name).inserted,
                    intent.operation == submission?.id, !intent.foreground,
                    intent.action == (replacement == nil ? .start : .restart)
                else { throw Problem("Invalid service admission") }
                var restart: RestartOperation?
                if let replacement {
                    guard let target = replacement.targets[name], target.id == id else {
                        throw Problem("Replacement target changed")
                    }
                    restart = RestartOperation(project: replacement.project, targets: [name: target])
                }
                let change = try register(
                    NetworkChange(project: project, requests: [:]),
                    creating: [],
                    deleting: [:],
                    declaration: nil,
                    replacement: restart,
                    localTargets: [name: id],
                    participants: [name],
                    intent: intent,
                    in: rows
                )
                changes.append(change)
            }
            if let replacement, Set(replacement.targets.keys) != seen {
                throw Problem("Incomplete restart admission")
            }
            if let submission { try rows.requireLinkedTargets(submission.id) }
            return changes
        }
    }

    private func register(
        _ change: NetworkChange,
        creating: Set<String>,
        deleting: [String: ContainerID],
        declaration: NetworkReservations?,
        replacement: RestartOperation?,
        localTargets: [String: ContainerID]?,
        participants: Set<String>?,
        intent: ProjectIntent?,
        in records: Records
    ) throws -> NetworkChange {
        if intent?.action == .up, !change.requests.isEmpty {
            throw Problem("Unexpected allocation override")
        }
        let restarting = replacement?.targets.mapValues(\.id) ?? [:]
        let users = Set(change.requests.keys.map(\.service))
            .union(change.removing.map(\.owner.service))
            .union(deleting.keys).union(restarting.keys).union(creating)
        if let participants, !users.isSubset(of: participants) {
            throw Problem("Incomplete transaction scope")
        }
        guard change.project == project, change.requests.keys.allSatisfy({ $0.project == project }),
            creating.isDisjoint(with: deleting.keys), creating.isDisjoint(with: restarting.keys),
            creating.isEmpty || (localTargets == nil && !change.retireProject)
        else { throw Problem("Invalid project transaction scope") }

        let selected = (participants ?? users).union(localTargets?.keys.map { $0 } ?? [])
        try requireResolvedStops(for: selected, in: records)
        let existing = try records.get(projectKey)
        let metadata = existing ?? ProjectMetadata()
        if existing == nil {
            try records.requireProjectCreation()
            try records.insertProject(metadata, named: project)
        }
        try records.checkProject(metadata, named: project)
        if !creating.isEmpty {
            guard try records.get(retirement) == nil else { throw Problem("Subnet release pending") }
            _ = try pendingOperations(in: records)
        }
        let planned = try reserveNames(creating, for: change.id, project: metadata, in: records)
        try records.put(projectKey, metadata)
        var request = change
        request.base = metadata.state.revision
        request.reservations = declaration
        var next = metadata.state
        // Registration fixes the desired topology. Only the participating
        // containers may later contribute requests to network preparation.
        let connections: [String: [Attachment]]
        if let intent, intent.action == .up {
            connections = intent.members.compactMapValues { member in
                guard member.needsNetworkGrant else { return nil }
                return (member.imageSource ?? member.boot?.spec)?.networks
            }
        } else {
            connections = change.requests.reduce(into: [:]) { $0[$1.key.service] = $1.value }
        }
        next.declare(connections, deleting: Set(deleting.keys), reservations: declaration)
        var containers = next.containers ?? metadata.inventory?.containers ?? [:]
        for (name, links) in connections where !links.isEmpty {
            let key = Key<Intent>(index.namespace, name)
            containers[name] = try planned[name] ?? records.get(key)?.id ?? ContainerID()
        }
        for name in deleting.keys { containers[name] = nil }
        next.containers = containers
        request.desired = next
        if let localTargets {
            guard deleting.isEmpty, declaration == nil,
                restarting.allSatisfy({ localTargets[$0.key] == $0.value })
            else {
                throw Problem("Inconsistent service operation")
            }
        }
        let key = try admissionKey(
            for: request,
            targets: localTargets,
            participants: participants,
            in: records
        )
        if request.needsNetwork || !connections.isEmpty, try records.get(abortKey) != nil {
            throw Problem("Network recovery pending")
        }
        if let intent { try records.supersedePredecessors(intent, namespace: index.namespace) }
        if let replacement {
            try recordRestart(request.id, expecting: replacement, declarations: intent, in: records)
        }
        if intent?.action == .down {
            try acceptRemovalHeads(deleting, group: request.id, metadata: metadata, in: records)
        }
        // A second stop can leave the manual bit unchanged. Bind even
        // ordinary starts to the command sequence observed at acceptance.
        var revisions = [String: UInt64]()
        let launching = (participants ?? [])
            .union(localTargets?.keys.map { $0 } ?? [])
            .union(request.requests.keys.map(\.service))
        for name in launching where deleting[name] == nil {
            let member = intent?.members[name]
            let admission =
                intent?.operation != nil && member?.demand.starts == true && replacement == nil
            if planned[name] != nil {
                // The reservation owns the initial revision until the disk exists.
                revisions[name] = admission ? 1 : 0
            } else {
                let key = Key<Intent>(index.namespace, name)
                guard var current = try records.get(key) else { continue }
                if admission {
                    guard member?.prior == current.id, current.restart == nil else {
                        throw Problem("Conflicting launch owner: \(name)")
                    }
                    try current.advanceHead(to: request.id, staging: intent?.action == .up)
                    try records.put(key, current)
                }
                revisions[name] = current.commandRevision
            }
        }
        if let intent {
            let members = intent.members
            guard participants == nil || participants == Set(members.keys),
                Set(members.filter { $0.value.demand == .create }.keys) == creating,
                Set(members.filter { $0.value.demand == .remove }.keys) == Set(deleting.keys)
            else { throw Problem("Incomplete resource declarations") }
            if let id = intent.operation {
                try records.linkRequest(
                    id,
                    transaction: change.id,
                    project: project,
                    incarnation: metadata.id,
                    intent: intent,
                    assigned: planned
                )
            }
        }
        let pending = Operation(
            intent: intent,
            launchRevisions: revisions.isEmpty ? nil : revisions,
            replacement: replacement,
            localTargets: localTargets,
            creating: planned.isEmpty ? nil : planned,
            participants: participants,
            change: request,
            deleting: deleting
        )
        try records.registerOperation(pending, key: key.name, project: metadata.id)
        try records.checkOperation(pending, key: key.name, project: metadata.id)
        if let intent { _ = try records.candidateStatus(pending, intent: intent) }
        try records.put(key, pending)
        return request
    }

    func decide(_ proposal: borrowing ProjectDecision) throws {
        var restored = [ContainerID: RestartHistory]()
        var dispatched = [ContainerID: UUID]()
        var generations = [ContainerID: UUID]()
        for target in proposal.launches {
            let id = target.record.id
            guard generations.updateValue(target.generation, forKey: id) == nil else {
                throw Problem("Duplicate activation target")
            }
            restored[id] = target.restored
            dispatched[id] = target.restartAttempt
        }
        try writeDecision(
            proposal.transaction,
            stopped: proposal.stopped,
            activating: proposal.launches.map(\.record),
            leases: proposal.leases,
            expected: proposal.snapshot,
            foreground: proposal.foreground,
            restoredHistory: restored,
            restartAttempts: dispatched,
            generations: generations,
            preserved: proposal.preserved
        )
    }

    /// Decisions without a live controller cannot attest to a running VM.
    func decide(
        _ transaction: TransactionID,
        stopped: [StoppedTarget] = [],
        activating: [Record],
        leases: [Owner: Lease],
        declaration: NetworkReservations?,
        foreground: [String] = [],
        restoredHistory: [ContainerID: RestartHistory] = [:],
        restartAttempts: [ContainerID: UUID] = [:],
        generations: [ContainerID: UUID] = [:]
    ) throws {
        try writeDecision(
            transaction,
            stopped: stopped,
            activating: activating,
            leases: leases,
            expected: nil,
            foreground: foreground,
            restoredHistory: restoredHistory,
            restartAttempts: restartAttempts,
            generations: generations,
            preserved: [:]
        )
    }

    private func writeDecision(
        _ transaction: TransactionID,
        stopped: [StoppedTarget],
        activating: [Record],
        leases: [Owner: Lease],
        expected: CandidateSnapshot?,
        foreground: [String],
        restoredHistory: [ContainerID: RestartHistory],
        restartAttempts: [ContainerID: UUID],
        generations: [ContainerID: UUID],
        preserved: [String: PublishedGeneration]
    ) throws {
        let removal = stopped.isEmpty ? nil : transaction
        try updateRetirements(removal, withdrawing: false) { records, observed in
            let key = try operationKey(transaction, in: records)
            guard var op = try records.get(key), op.change.id == transaction, !op.committed,
                var metadata = try records.get(projectKey)
            else { throw Problem("Unexpected project transaction") }

            try records.checkOperation(op, key: key.name, project: metadata.id)
            let declaration = op.change.reservations
            if let intent = op.intent {
                let current = try candidate(transaction, in: records).2
                guard current == expected else { throw Problem("Project decision changed") }
                let ready = current.status.members.filter { $0.value.resident }.mapValues(\.target.id)
                guard current.canDecide,
                    ready.count == activating.count,
                    activating.allSatisfy({
                        ready[$0.service] == $0.id
                            && current.status.members[$0.service]?.attempt == generations[$0.id]
                    }),
                    intent.action == .restart || intent.action == .start || current.status.failures.isEmpty
                else { throw Problem("Incomplete candidate decision") }
                if let request = intent.operation {
                    for (service, failure) in current.status.failures {
                        try records.change(
                            """
                            UPDATE request_members SET detail=? WHERE request=? AND candidate=? AND service=?
                            AND outcome IS NULL
                            """,
                            [failure, request.uuidString, transaction.description, service]
                        )
                    }
                }
                if intent.action == .start {
                    for name in current.status.failures.keys {
                        op.launchAttempts?[name] = nil
                    }
                }
            }
            let membership = try records.membership(of: metadata, named: project)
            let revision = metadata.state.revision
            if let targets = op.localTargets {
                guard activating.allSatisfy({ targets[$0.service] == $0.id }),
                    declaration == nil, foreground.isEmpty, op.deleting.isEmpty
                else { throw Problem("Invalid service operation") }
            }

            var deletions = DeletionTargets(op.deleting)
            for target in stopped {
                guard target.owner.project == project, target.transaction == transaction else {
                    throw Problem("Stale stop confirmation")
                }
                try deletions.confirm(target.owner.service, id: target.id)
            }
            try deletions.verify()
            let inherited = try records.handoffAllocations(of: stopped, to: op, project: metadata.id)
            if !inherited.isEmpty { op.inheritedReturns = inherited }

            guard let desired = op.change.desired, desired.id == metadata.id else {
                throw Problem("Project replaced")
            }
            if op.localTargets == nil {
                guard metadata.state.revision == op.change.base else {
                    throw Problem("Project revision changed")
                }
                metadata.state = desired
            } else if let targets = op.localTargets {
                // A disjoint declaration may have committed while the guest was starting.
                // Validate the original owners and never restore the old declaration.
                for (name, id) in targets {
                    let item = try records.get(Key<Intent>(index.namespace, name))
                    guard item?.id == id, item?.deleting == false,
                        desired.connections[name] == metadata.state.connections[name]
                    else { throw Problem("Local transaction owner changed") }
                }
            }
            if let participants = op.participants {
                guard participants.isSuperset(of: activating.map(\.service)),
                    participants.isSuperset(of: foreground)
                else { throw Problem("Decision exceeds admitted targets") }
            }

            try records.verifyPreservations(of: op, verified: preserved, membership: membership)
            try op.verifyReservations(activating)
            try op.bindPublication(activating, generations: generations, in: records)
            var resolved = op.deleting
            for record in activating { resolved[record.service] = record.id }
            // Validate the old assignments before any changes in this transaction.
            try supersedeStops(resolved, in: records)

            for record in activating {
                let key = Key<Intent>(index.namespace, record.service)
                guard var intent = try records.get(key), intent.id == record.id, !intent.deleting else {
                    throw Problem("Cannot activate replacement storage")
                }
                try intent.verifiedHistory()
                // A stop can commit after the controller supplied its evidence.
                // Recheck both the manual bit and the dispatched generation here.
                guard intent.manuallyStopped == record.manuallyStopped else {
                    throw Problem("Stop superseded activation: \(record.service)")
                }
                if let revision = op.launchRevisions?[record.service], intent.commandRevision != revision {
                    throw Problem("Activation superseded: \(record.service)")
                }
                if let issued = op.launchAttempts?[record.service], generations[record.id] != issued {
                    throw Problem("Activation did not match reserved VM: \(record.service)")
                }
                try op.verifyReplacement(
                    of: record,
                    in: metadata.id,
                    current: intent,
                    attempt: restartAttempts[record.id]
                )
                try records.checkDisk(intent, project: metadata.id, service: record.service)
                if let planned = op.creating?[record.service] {
                    try records.assign(
                        planned,
                        project: metadata.id,
                        service: record.service,
                        reservation: transaction
                    )
                } else if membership[record.service] == .vacant && intent.pendingCreation == true {
                    try records.assign(
                        record.id,
                        project: metadata.id,
                        service: record.service,
                        reservation: nil
                    )
                } else {
                    guard membership[record.service] == .assigned(record.id) else {
                        throw Problem("Missing activation owner")
                    }
                }
                intent.networkRelease = nil
                intent.resetAllocation()
                try records.saveEvidence(LogCheckpoint.key(record.id), nil)
                intent.history = restoredHistory[record.id]
                intent.launchGeneration = generations[record.id] ?? restartAttempts[record.id]
                if op.intent?.operation != nil, intent.head?.operation != transaction {
                    throw Problem("Command superseded before publication: \(record.service)")
                }
                intent.head?.priorAllocationRevision = nil
                intent.manuallyStopped = false
                intent.restart = nil
                intent.pendingCreation = nil
                try intent.verifiedHistory()
                let owner = Owner(project: project, service: record.service)
                if let lease = leases[owner] {
                    try records.retain(lease, for: owner, project: metadata.id, target: record.id)
                    intent.links = lease.links
                }
                try records.saveManualState(intent, at: key)
            }

            if !foreground.isEmpty {
                var attached = [String: ContainerID]()
                for service in foreground {
                    guard let intent = try records.get(Key<Intent>(index.namespace, service)),
                        !intent.deleting
                    else {
                        throw Problem("Missing foreground target: \(service)")
                    }
                    attached[service] = intent.id
                }
                try records.checkForeground(attached, operation: transaction, project: metadata.id)
                op.foreground = attached
            }

            for (name, id) in op.deleting {
                let key = Key<Intent>(index.namespace, name)
                guard let intent = try records.get(key), intent.id == id,
                    membership[name] == .assigned(id)
                        || (intent.pendingCreation == true && membership[name] == .vacant),
                    op.intent?.action != .down || intent.pendingCreation == true
                        || intent.head?.operation == transaction,
                    intent.manuallyStopped || intent.pendingCreation == true,
                    metadata.state.containers?.values.contains(id) != true
                else { throw Problem("Cannot remove replacement storage") }

                guard let receipt = observed[name], receipt.id == id, receipt.storage == intent.storage,
                    receipt.projectID == metadata.id, receipt.operation == transaction
                else { throw Problem("Retirement observation changed") }
                try records.transfer(receipt, from: intent)
            }

            if let declaration {
                try NetworkReservationStore(self).save(declaration, in: records)
            }
            var members = membership.services.compactMapValues { slot -> ContainerID? in
                if case .assigned(let id) = slot { return id }
                return nil
            }
            for record in activating { members[record.service] = record.id }
            for name in op.deleting.keys { members[name] = nil }
            let expected =
                try declaration ?? metadata.inventory?.reservations
                ?? records.get(NetworkReservationStore(self).key) ?? NetworkReservations()
            metadata.inventory = ProjectInventory(containers: members, reservations: expected)
            if op.localTargets == nil { metadata.retiring = op.change.retireProject }
            if metadata.retiring && !op.change.needsNetwork {
                try trackSubnetRelease(transaction, in: records)
            }
            if op.localTargets == nil { metadata.lastCommit = transaction }
            try records.advanceProject(metadata, replacing: revision)
            guard
                try records.change(
                    "UPDATE operations SET committed=1,foreground=? WHERE id=? AND committed=0 AND withdrawing=0",
                    [op.foreground == nil ? "0" : "1", transaction.description]
                ) == 1
            else { throw Problem("Transaction decision changed") }
            op.committed = true
            try records.put(projectKey, metadata)
            try records.put(key, op)
        }
    }

    // An abort is irrevocable. Keep its network receipt separate so it cannot
    // strand unrelated, network-free operations in the same project.
    var abortRequest: Key<OperationRequest> { Key("abort-requests", project) }
    var abortKey: Key<TransactionID> { Key("aborts", project) }

    func pendingAbort() throws -> TransactionID? {
        try db.read { try $0.get(abortKey) }
    }

    // Once a member has retired, its pre-withdrawal VM and disk observations
    // cannot be replayed. Compare the frozen decision and its revision.
    func isWithdrawing(_ candidate: CandidateSnapshot) throws -> Bool {
        try db.read { rows in
            let key = try operationKey(candidate.request.id, in: rows)
            guard let op = try rows.get(key), let owner = op.change.desired?.id else { return false }
            try rows.checkOperation(op, key: key.name, project: owner)
            return try matchesWithdrawal(candidate, operation: op, in: rows)
        }
    }

    private func matchesWithdrawal(
        _ candidate: CandidateSnapshot,
        operation: Operation,
        in rows: Records
    ) throws -> Bool {
        guard candidate.decision == .withdrawing, candidate.request == operation.change,
            candidate.intent == operation.intent, candidate.request.project == project
        else { return false }
        return try rows.select(
            "SELECT resource_revision FROM operations WHERE id=? AND withdrawing=1 AND committed=0",
            [candidate.request.id.description]
        ) == [[String(candidate.status.revision)]]
    }

    func settleWithdrawal(_ proof: WithdrawalSettlement) throws -> WithdrawalDisposition {
        try db.update { rows in
            let id = proof.transaction
            let key = try operationKey(id, in: rows)
            guard let op = try rows.get(key), op.change.id == id, op.change.project == project,
                !op.committed, let owner = op.change.desired?.id
            else { throw UnknownDecision(transaction: id) }
            try rows.checkOperation(op, key: key.name, project: owner)
            if op.intent != nil {
                guard let candidate = proof.candidate,
                    try matchesWithdrawal(candidate, operation: op, in: rows)
                else { throw UnknownDecision(transaction: id) }
            } else if proof.candidate != nil {
                throw UnknownDecision(transaction: id)
            }

            if op.change.needsNetwork {
                guard key.name == operation.name else { throw Problem("Unexpected local network change") }
                try transferAbort(op, in: rows)
                return .remote
            }

            try rows.finishOperation(op, key: key)
            if op.creating != nil { try rows.observeWithdrawalStops(project: project) }
            return .local
        }
    }

    private func transferAbort(_ op: Operation, in records: Records) throws {
        let transaction = op.change.id
        guard try records.get(abortKey) == nil else { throw Problem("Invalid abort decision") }
        if let id = op.requestID {
            let owner = try records.activeRequest(id)
            try records.saveEvidence(abortRequest, owner)
        }
        try records.saveEvidence(abortKey, transaction)
        try records.saveEvidence(abortTarget, PrepareTarget(op.change))
        try bindCleanup(
            .abort,
            to: transaction,
            in: records,
            prior: op.decisionAttempts ?? RecoveryAttempts()
        )
        try records.finishOperation(op, key: operation)
    }

    func deferAbort(_ transaction: TransactionID) throws {
        try db.update { rows in
            guard let op = try projectOperation(in: rows), op.change.id == transaction,
                op.intent == nil, !op.committed
            else { throw Problem("Invalid abort decision") }
            try transferAbort(op, in: rows)
        }
    }

    func finishAbort(_ proof: AbortCompletion) throws {
        guard proof.project == project else { throw Problem("Abort project changed") }
        let transaction = proof.id
        try db.update { records in
            guard try records.get(abortKey) == transaction else { throw Problem("Stale abort") }
            let target = try records.get(abortTarget)
            if let target, target.transaction != transaction || target.project != project {
                throw Problem("Mismatched network cancellation")
            }
            let peer = try remoteAbortPeer(transaction, in: records)
            let claim = try records.get(remoteClaim)
            guard claim?.peer == peer, claim == nil || claim?.id == transaction else {
                throw UnknownDecision(transaction: transaction)
            }
            try records.queueAcknowledgement(transaction, peer: target?.instance ?? peer)
            try records.saveEvidence(remoteClaim, nil)
            try records.saveEvidence(abortTarget, nil)
            try records.saveEvidence(abortKey, nil)
            try records.saveEvidence(abortRequest, nil)
            try settleCleanup(.abort, id: transaction, in: records)
            try records.observeWithdrawalStops(project: project)
        }
    }


    /// Absence of an operation is never evidence that a launch may be stopped.
    func activationDecision(_ transaction: TransactionID) throws -> ActivationDecision {
        try db.read { records in
            guard
                let current = try pendingOperations(in: records).first(where: { $0.change.id == transaction })
            else {
                return .unknown
            }
            return current.committed ? .committed : .abortable
        }
    }

    /// A project head alone cannot authorize retiring a controller. Read the
    /// committed participant set while its independent SQL witnesses exist.
    func foregroundTargets(_ transaction: TransactionID) throws -> [String: ContainerID] {
        try db.read { rows in
            guard let operation = try projectOperation(in: rows), operation.committed,
                operation.change.id == transaction, let foreground = operation.foreground
            else { throw UnknownDecision(transaction: transaction) }
            return foreground
        }
    }

    func committedRemoval(_ id: TransactionID) throws -> (ProjectID, [String: ContainerID]) {
        try db.read { rows in
            guard let metadata = try projectMetadata(in: rows),
                let op = try projectOperation(in: rows), op.committed, op.change.id == id,
                !op.deleting.isEmpty, op.change.desired?.id == metadata.id
            else { throw UnknownDecision(transaction: id) }
            let current = try rows.membership(of: metadata, named: project)
            for (name, target) in op.deleting {
                guard current[name].id != target else { throw Problem("Still assigned: \(name)") }
                try rows.requireUnassigned(target, in: metadata)
            }
            return (metadata.id, op.deleting)
        }
    }

    /// A historical lastCommit can confirm a decision but cannot identify
    /// the declaration to mutate. Dispatch requires its original change.
    func committedChange(_ transaction: TransactionID) throws -> NetworkChange {
        try db.read { rows in
            guard
                let operation = try pendingOperations(in: rows).first(where: { $0.change.id == transaction }),
                operation.committed, operation.change.project == project
            else { throw UnknownDecision(transaction: transaction) }
            return operation.change
        }
    }

    func committed(_ transaction: TransactionID) throws -> Bool {
        try db.read { records in
            if let current = try pendingOperations(in: records).first(where: { $0.change.id == transaction })
            {
                return current.committed
            }
            return try records.get(projectKey)?.lastCommit == transaction
        }
    }

    func publish(_ proof: PublicationProof) throws {
        try settle(.live(proof))
    }

    func finish(_ proof: OperationCompletion) throws {
        try settle(.decision(proof))
    }

    private func settle(_ review: PublicationReview) throws {
        let proof = review.completion
        guard proof.project == project else { throw Problem("Operation project changed") }
        let transaction = proof.id
        let withdrawal = proof.inheritedProject != nil && !proof.committed ? transaction : nil
        try updateRetirements(withdrawal, withdrawing: true) { records, observed in
            let key = try operationKey(transaction, in: records)
            guard var operation = try records.get(key), operation.change.id == transaction,
                operation.change.project == project, operation.committed == proof.committed
            else {
                throw Problem("Stale operation")
            }
            if let inherited = proof.inheritedProject, operation.change.desired?.id != inherited {
                throw Problem("Inherited project changed")
            }
            if operation.committed {
                guard let owner = operation.change.desired?.id else { throw Problem("No publication owner") }
                try records.checkOperation(operation, key: key.name, project: owner)
                let published = try records.verifyPublication(operation, using: review)
                let changed = published != (operation.publishedAttempts ?? [:])
                if changed { operation.publishedAttempts = published }
                if review.retainsOperation {
                    if changed { try records.put(key, operation) }
                    try records.verifyRetainedPublication(operation, at: key, project: owner)
                    return
                }
            } else if let owner = proof.inheritedProject {
                try records.checkOperation(operation, key: key.name, project: owner)
                try records.withdrawCreations(operation, project: owner, observed: observed)
            }
            try records.queueAcknowledgement(transaction, peer: operation.change.instance)
            try records.finishOperation(operation, key: key, completion: proof)
            if !operation.committed, operation.creating != nil {
                try records.observeWithdrawalStops(project: project)
            }
            if let project = try records.get(projectKey), project.retiring,
                try records.keys(index.namespace).isEmpty
            {
                try records.put(NetworkReservationStore(self).key, nil)
                try records.retireProject(projectKey)
            }
        }
    }

    var retirement: Key<SubnetRelease> { Key("retiring-subnets", project) }

    fileprivate func trackSubnetRelease(_ id: TransactionID, in records: Records) throws {
        guard try records.get(retirement) == nil else { return }
        let metadata = try records.get(projectKey)
        // A dynamic network leaves a declaration even after its last NIC is gone.
        let declared = (metadata?.state.revision ?? 0) > 0
        let ranges = try NetworkReservationStore(self).protectedSubnets(in: records)
        guard declared || !ranges.isEmpty else { return }
        try records.saveEvidence(retirement, SubnetRelease(id: id, owner: metadata?.id))
        try bindCleanup(.subnets, to: id, in: records)
    }

    func pendingRelease() throws -> SubnetRelease? {
        try db.read { try $0.get(retirement) }
    }

    func finishRelease(_ proof: ReleaseCompletion) throws {
        guard proof.project == project else { throw Problem("Release project changed") }
        try db.update { records in
            guard try records.get(retirement) == proof.release else { throw Problem("Stale subnet release") }
            try records.saveEvidence(retirement, nil)
            try records.resolveDeclaration(proof)
            try settleCleanup(.subnets, id: proof.release.id, in: records)
        }
    }

    static func operationNames(in home: URL) throws -> Set<String> {
        try Database(home: home).read {
            try Set($0.keys("operations").map { String($0.prefix { $0 != "/" }) }).union($0.keys("aborts"))
                .union($0.keys("retiring-subnets")).union($0.keys("stops")).union($0.keys("migration"))
        }
    }

    static func unfinishedProjects(in home: URL) throws -> Set<String> {
        try LocalStorage(home: home).unfinishedProjects()
    }

    static func unfinishedDeclarations(in home: URL) throws -> Set<String> {
        var names = try operationNames(in: home)
        try Database(home: home).read { rows in
            for name in try rows.projectNames() {
                let namespace = "containers/" + name
                for service in try rows.keys(namespace) {
                    switch try rows.inspect(Key<Intent>(namespace, service)) {
                    case .available(let intent):
                        if !intent.deleting, intent.pendingCreation != true, intent.restart == nil {
                            continue
                        }
                    case .damaged, .absent:
                        break
                    }
                    names.insert(name)
                    break
                }
            }
        }
        return names
    }

    static func pending(in home: URL) throws -> [String: Operation] {
        try Database(home: home).read { records in
            var operations = [String: Operation]()
            for name in try records.keys("operations") {
                operations[name] = try records.get(Key("operations", name))
            }
            return operations
        }
    }

    static func projects(in home: URL) throws -> [String] {
        try Database(home: home).read { try $0.projectNames() }
    }

}


struct NetworkReservationStore {
    let anchor: ContainerFiles
    var key: Key<NetworkReservations> { Key("reservations", anchor.project) }
    var db: Database { anchor.db }

    init(home: URL, project: String) throws {
        anchor = try ContainerFiles(home: home, project: project, service: "reservations")
    }

    init(_ files: ContainerFiles) { anchor = files }

    // A committed inventory can protect address space during handoff. It cannot
    // authorize a launch or replace a damaged reservation record.
    func protectedSubnets() throws -> Set<String> {
        try db.read { records in
            // A retiring declaration can outlive its removal on networkd.
            // Reinstalling it here would undo the remote commit on every handoff.
            if let metadata = try records.get(anchor.projectKey), metadata.retiring,
                metadata.inventory?.containers.isEmpty == true,
                let operation = try records.get(anchor.operation),
                operation.committed, operation.change.retireProject,
                operation.change.project == anchor.project, operation.change.desired == metadata.state,
                operation.change.id == metadata.lastCommit
            {
                try records.checkProject(metadata, named: anchor.project)
                try records.checkOperation(operation, key: anchor.operation.name, project: metadata.id)
                return []
            }
            return try protectedSubnets(in: records)
        }
    }

    fileprivate func protectedSubnets(in records: Records) throws -> Set<String> {
        guard let committed = try records.get(anchor.projectKey)?.inventory?.reservations else {
            let primary = try records.get(key) ?? NetworkReservations()
            try NetworkRules.validate(primary)
            return Set(primary.subnets.values)
        }
        try NetworkRules.validate(committed)
        var protected = Set(committed.subnets.values)
        if let primary = try? records.get(key), primary != committed,
            (try? NetworkRules.validate(primary)) != nil
        {
            protected.formUnion(primary.subnets.values)
        }
        return protected
    }

    func load(validating services: Set<String>? = nil) throws -> NetworkReservations {
        try db.read { try verified(in: $0, services: services) }
    }

    func verified(in records: Records, services: Set<String>? = nil) throws -> NetworkReservations {
        do {
            let addresses = try records.get(key) ?? NetworkReservations()
            if let inventory = try records.get(anchor.projectKey)?.inventory {
                guard inventory.reservations == addresses else {
                    throw Problem("Reservation record disagrees with committed project")
                }
                for (service, id) in inventory.containers {
                    if let services, !services.contains(service) { continue }
                    let entry = try records.get(Key<Intent>(anchor.index.namespace, service))
                    guard entry?.id == id, entry?.deleting == false else {
                        throw Problem("Missing or replaced container index for \(service)")
                    }
                }
            }
            try NetworkRules.validate(addresses)
            return addresses
        } catch {
            throw Problem("Invalid network reservations for \(anchor.project): \(error)")
        }
    }

    func save(_ addresses: NetworkReservations) throws {
        try db.update { try save(addresses, in: $0) }
    }

    func save(_ addresses: NetworkReservations, in records: Records) throws {
        try records.put(key, addresses.isEmpty ? nil : addresses)
    }

    static func clear(in home: URL, project: String, expected: ProjectID? = nil) throws {
        let store = try Self(home: home, project: project)
        try store.db.update { records in
            try store.retire(expected: expected, in: records)
        }
    }

    func retire(expected: ProjectID?, in records: Records) throws {
        if let expected, let current = try records.get(anchor.projectKey), current.id != expected {
            throw Problem("Cannot clear a replacement project")
        }
        guard try records.keys(anchor.index.namespace).isEmpty else {
            throw Problem("Project still in use")
        }
        try anchor.trackSubnetRelease(TransactionID(), in: records)
        try records.put(key, nil)
        try records.retireProject(anchor.projectKey)
    }
}
