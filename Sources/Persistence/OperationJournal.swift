import Domain
import Foundation
import Lifecycle

/// The operation outlives its project. These historical references must
/// remain valid even after a name or a disk has been retired.
extension Records {
    // Store the receipt independently of the mutable result projection.
    static let operationJournal = """
        CREATE TABLE requests(
            id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL, incarnation TEXT,
            action TEXT NOT NULL, deadline REAL NOT NULL, revision INTEGER NOT NULL DEFAULT 0,
            terminal INTEGER NOT NULL DEFAULT 0 CHECK(terminal IN (0,1))
        );
        CREATE TABLE request_members(
            request TEXT NOT NULL REFERENCES requests(id) ON DELETE RESTRICT,
            service TEXT NOT NULL, original TEXT, disk TEXT, candidate TEXT, demand TEXT,
            outcome TEXT CHECK(outcome IN ('achieved','failed','superseded','pending')), detail TEXT,
            PRIMARY KEY(request,service), UNIQUE(candidate,service)
        );
        CREATE INDEX open_requests ON requests(id) WHERE terminal=0;
        CREATE TABLE request_receipts(
            request TEXT NOT NULL, service TEXT NOT NULL,
            original TEXT, disk TEXT, candidate TEXT, demand TEXT,
            kind TEXT NOT NULL CHECK(kind IN
                ('vacant','published','preserved','removed','released','stopped','withdrawn',
                 'failed','superseded')),
            outcome TEXT GENERATED ALWAYS AS (
                CASE WHEN kind IN ('failed','superseded') THEN kind ELSE 'achieved' END
            ) VIRTUAL,
            attempt TEXT,
            CHECK((kind='published') = (attempt IS NOT NULL)),
            CHECK((kind='vacant' AND candidate IS NULL AND demand IS NULL AND disk IS NULL)
                OR (candidate IS NOT NULL AND demand IS NOT NULL AND (
                    kind IN ('failed','superseded')
                    OR (kind='published' AND demand IN ('create','launch','replace'))
                    OR (kind='preserved' AND demand='preserve')
                    OR (kind='removed' AND demand='remove')
                    OR (kind='released' AND demand='remove')
                    OR (kind='stopped' AND demand='stop')
                    OR (kind='withdrawn' AND demand='withdraw')
                ))),
            PRIMARY KEY(request,service),
            FOREIGN KEY(request,service) REFERENCES request_members(request,service) ON DELETE RESTRICT
        );
        """

    fileprivate enum Achievement {
        case vacant
        case published(String)
        case preserved, removed, released, stopped, withdrawn

        var fields: (kind: String, attempt: String) {
            switch self {
            case .vacant: ("vacant", "")
            case .published(let attempt): ("published", attempt)
            case .preserved: ("preserved", "")
            case .removed: ("removed", "")
            case .released: ("released", "")
            case .stopped: ("stopped", "")
            case .withdrawn: ("withdrawn", "")
            }
        }
    }

    fileprivate func attest(_ evidence: Achievement, request: UUID, service: String) throws {
        let fields = evidence.fields
        try persistReceipt(
            request,
            service: service,
            kind: fields.kind,
            attempt: fields.attempt,
            outcome: .achieved
        )
    }

    private func attestFailure(_ outcome: OperationResult.Outcome, request: UUID, service: String) throws {
        guard outcome == .failed || outcome == .superseded else { throw Problem("Missing failure outcome") }
        try persistReceipt(request, service: service, kind: outcome.rawValue, attempt: "", outcome: outcome)
    }

    private func persistReceipt(
        _ request: UUID,
        service: String,
        kind: String,
        attempt: String,
        outcome: OperationResult.Outcome
    ) throws {
        guard
            try change(
                """
                INSERT INTO request_receipts(request,service,original,disk,candidate,demand,kind,attempt)
                SELECT request,service,original,disk,candidate,demand,?,NULLIF(?,'') FROM request_members
                WHERE request=? AND service=? AND outcome=?
                """,
                [kind, attempt, request.uuidString, service, outcome.rawValue]
            ) == 1
        else { throw Problem("Missing receipt owner: \(service)") }

        // An INSERT count cannot prove what survived the write. Do this while
        // the original owner can still roll back without exposing a batch.
        let stored = try receiptObservations(request, service: service)
        guard stored.count == 1, let item = stored.first, item.matches,
            item.kind == kind, item.attempt == attempt
        else { throw Problem("Unverified operation receipt: \(service)") }
    }

    func hasMatchingReceipts(_ id: UUID) throws -> Bool {
        try receiptObservations(id).allSatisfy(\.matches)
    }

    private func receiptObservations(_ id: UUID, service: String? = nil) throws -> [ReceiptObservation] {
        let rows = try select(
            """
            SELECT r.action, coalesce(m.demand,''), coalesce(c.kind,''), coalesce(c.attempt,''),
                   (CASE WHEN m.outcome='pending' THEN NULL ELSE m.outcome END) IS c.outcome,
                   c.original IS m.original AND c.disk IS m.disk AND c.candidate IS m.candidate
                     AND c.demand IS m.demand,
                   d.state IS 'started' AND d.service IS c.service AND d.container_id IS c.disk
                     AND (r.incarnation IS NULL OR d.project_id IS r.incarnation),
                   coalesce(d.reason,''), d.source IS c.candidate, d.candidate IS c.candidate
            FROM request_members m JOIN requests r ON r.id=m.request
            LEFT JOIN request_receipts c ON c.request=m.request AND c.service=m.service
            LEFT JOIN launch_deliveries d ON d.attempt=c.attempt
            WHERE m.request=? AND (?2='' OR m.service=?2)
            """,
            [id.uuidString, service ?? ""]
        )
        return rows.map(ReceiptObservation.init)
    }
}


/// SQLite constraints protect individual rows. This contract joins the
/// original action, the member's role and the delivery that proves it.
private struct ReceiptObservation {
    let action: Action?
    let demand: String
    let kind: String
    let attempt: String
    let sameOutcome, sameMember: Bool
    let delivery: PublicationDelivery

    init(_ row: [String]) {
        action = Action(rawValue: row[0])
        demand = row[1]
        kind = row[2]
        attempt = row[3]
        sameOutcome = row[4] == "1"
        sameMember = row[5] == "1"
        delivery = PublicationDelivery(
            started: row[6] == "1",
            reason: row[7],
            sameSource: row[8] == "1",
            sameCandidate: row[9] == "1"
        )
    }

    var matches: Bool {
        guard sameOutcome, let action else { return false }
        if kind.isEmpty { return true }
        guard sameMember, (kind == "published") == !attempt.isEmpty else { return false }

        switch (action, demand, kind) {
        case (.up, "create", "published"), (.up, "launch", "published"), (.start, "launch", "published"),
            (.restart, "launch", "published"), (.restart, "replace", "published"):
            return delivery.proves(action)
        case (.up, "preserve", "preserved"), (.start, "preserve", "preserved"),
            (.stop, "stop", "stopped"), (.stop, "withdraw", "withdrawn"),
            (.down, "remove", "removed"), (.down, "remove", "released"),
            (.stop, "", "vacant"), (.down, "", "vacant"):
            return true
        case (_, _, "failed"), (_, _, "superseded"): return true
        default: return false
        }
    }
}


private struct ImageCleanupReceipt: Codable, Equatable {
    let request: UUID
    let project: String
    let selected: [String]
    let mode: RemoveImages

    var key: Key<Self> { Key("completed-image-removals", request.uuidString) }
}

extension Records {
    func checkImageSources(_ intent: ProjectIntent, request id: UUID) throws {
        guard let request = try activeRequest(id), request.id == id, request.action == .up,
            intent.operation == id, Set(request.targets.keys) == Set(intent.members.keys)
        else { throw Problem("Unknown image request") }
        let definition: ProjectSpec
        switch request.command {
        case .up(let project, _, _), .foregroundUp(let project, _, _): definition = project
        default: throw Problem("Image preparation not requested")
        }
        for (name, member) in intent.members {
            guard let image = member.boot, definition.services[name] == image.spec,
                image.spec == member.imageSource
            else { throw Problem("Image resolution did not match the admitted specification") }
        }
    }

    func confirmImageCleanup(_ proof: borrowing ImageRemovalConfirmation) throws {
        let id = proof.request
        guard let spec = try activeRequest(id), spec.id == id,
            case .down(let selected, let mode) = spec.command,
            spec.project == proof.project, selected == proof.selected, mode == proof.mode,
            spec.removalTargets == proof.targets
        else { throw Problem("Image cleanup request changed") }
        let receipt = ImageCleanupReceipt(request: id, project: spec.project, selected: selected, mode: mode)
        guard try get(receipt.key) == nil else { throw Problem("Image removal already confirmed") }
        try put(receipt.key, receipt)
    }
}

/// An empty down has no member row. Its result must have positive
/// evidence even when there was no declaration to release.
private enum DeclarationOutcome: Codable, Equatable {
    case withdrawing(RemoteAbort)
    case notRequired
    case waiting(SubnetRelease)
    case released(SubnetRelease)
}

/// Terminal queries no longer have a live request. Retain its immutable
/// identity and the exact receipt types, without retaining the Compose file.
private struct Completion: Codable, Equatable {
    let project: String
    let incarnation: String
    let action: String
    let deadline: TimeInterval
    let revision: String
    private let members: [Member]
    let foreground: Bool
    let removal: RemoveImages?
    let images: [ImageUse]?
    let targets: [String: ContainerID?]
    let expectedRevisions: [String: UInt64]
    let dependencies: [String: ContainerID]
    let dependencyScopes: [String: Set<String>]?
    let retained: [String: PublishedGeneration]?

    static func key(_ id: UUID) -> Key<Self> { Key("operation-completions", id.uuidString) }

    init(_ request: OperationRequest, in rows: Records) throws {
        if case .foregroundUp = request.command { foreground = true } else { foreground = false }
        if case .down(_, let mode) = request.command { removal = mode } else { removal = nil }
        images = request.removalTargets
        targets = request.targets
        expectedRevisions = request.expectedRevisions
        dependencies = request.dependencies
        dependencyScopes = request.dependencyScopes
        retained = request.retained
        project = request.project
        incarnation = request.incarnation?.description ?? ""
        action = request.action.rawValue
        deadline = request.expires.timeIntervalSince1970
        let header = try rows.select("SELECT revision FROM requests WHERE id=?", [request.id.uuidString])
        guard let serial = header.first?.first else { throw Problem("Missing completion owner") }
        revision = serial
        members = try Self.receipts(request.id, in: rows)
        guard matchesSelection else { throw Problem("Terminal request selection changed") }
    }

    // SQL rows and stored payloads cross the same shape check before any field can be read.
    private struct Member: Codable, Equatable {
        let service, original, disk, candidate, demand, kind, attempt, project: String

        init(_ fields: [String]) throws {
            guard fields.count == 8 else { throw Problem("Invalid completion receipt") }
            service = fields[0]
            original = fields[1]
            disk = fields[2]
            candidate = fields[3]
            demand = fields[4]
            kind = fields[5]
            attempt = fields[6]
            project = fields[7]
        }


        init(from decoder: Decoder) throws {
            try self.init(decoder.singleValueContainer().decode([String].self))
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode([service, original, disk, candidate, demand, kind, attempt, project])
        }
    }

    private var matchesSelection: Bool {
        guard members.count == targets.count, Set(members.map(\.service)) == Set(targets.keys) else {
            return false
        }
        return members.allSatisfy { member in
            guard let original = targets[member.service] else { return false }
            if let generation = retained?[member.service] {
                guard original == generation.container, member.demand == "preserve" else { return false }
            }
            return member.original == (original?.description ?? "")
        }
    }

    private static func receipts(_ id: UUID, in rows: Records) throws -> [Member] {
        try rows.select(
            """
            SELECT m.service,coalesce(m.original,''),coalesce(m.disk,''),coalesce(m.candidate,''),
                   coalesce(m.demand,''),coalesce(c.kind,''),coalesce(c.attempt,''),coalesce(d.project_id,'')
            FROM request_members m LEFT JOIN request_receipts c
            ON c.request=m.request AND c.service=m.service
            LEFT JOIN launch_deliveries d ON d.attempt=c.attempt
            WHERE m.request=? ORDER BY m.service
            """,
            [id.uuidString]
        ).map(Member.init)
    }

    func matches(_ id: UUID, in rows: Records) throws -> Bool {
        for member in members where member.kind == "preserved" {
            // Old terminal results predate pinned generations. They remain
            // historical only and never authorize a new preservation.
            guard let retained else { continue }
            guard let generation = retained[member.service],
                try rows.hasDelivery(generation, project: incarnation, service: member.service)
            else { return false }
        }
        return try matchesSelection
            && rows.select(
                """
                SELECT project,coalesce(incarnation,''),action,revision FROM requests
                WHERE id=? AND terminal=1 AND deadline=?
                """,
                [id.uuidString, String(deadline)]
            ) == [[project, incarnation, action, revision]]
            && Self.receipts(id, in: rows) == members
    }

}

private enum Requests {
    static func request(_ id: UUID) -> Key<OperationRequest> { Key("operation-requests", id.uuidString) }
    static func result(_ id: UUID) -> Key<OperationResult> { Key("operation-results", id.uuidString) }
    // A project may outlive its last service. Its declaration has no
    // request_members row on which to record a pending network release.
    static func declaration(_ id: UUID) -> Key<DeclarationOutcome> {
        Key("request-declarations", id.uuidString)
    }
}

extension ContainerFiles {
    /// Called inside the write that also claims the names and command heads.
    func admit(
        _ request: OperationRequest,
        members: ProjectIntent? = nil,
        images: ImageRemovalJournal.Intake? = nil,
        in rows: Records
    ) throws {
        guard request.project == project else { throw Problem("Foreign operation project") }
        if request.action != .stop {
            let current = try membership(in: rows)
            let removing = request.action == .down
            guard request.incarnation == current?.id || (removing && current == nil),
                request.targets.allSatisfy({
                    current?[$0.key].id == $0.value || (removing && current?[$0.key].id == nil)
                })
            else { throw Problem("Request membership changed") }
            for (name, original) in request.targets {
                guard let id = original else { continue }
                if removing && current?[name].id == nil { continue }
                let key = Key<Intent>(index.namespace, name)
                guard let intent = try rows.get(key), intent.id == id,
                    request.expectedRevisions[name] == intent.commandRevision
                else { throw Problem("Stale command head for \(name)") }
            }
            for (name, id) in request.dependencies {
                guard current?[name] == .assigned(id) else {
                    throw Problem("Dependency changed: \(name)")
                }
            }
        }
        guard request.expires > Date() else {
            if request.action == .stop { throw StopAdmissionExpired() }
            throw Problem("Request expired before admission")
        }
        if request.action == .down {
            guard let images else { throw Problem("Missing image removal observation") }
            let bound = try images.bind(request, members: members, in: rows)
            try rows.bindRemoval(bound)
        } else if case .foregroundUp = request.command, let members {
            try rows.insertRequest(request.publishedBy(members))
        } else {
            try rows.insertRequest(request)
        }
        guard request.action == .down || request.action == .stop else { return }

        // Vacant names have no controller to report a result. Their evidence
        // must be obtained before a successor can acquire the same name.
        for name in request.targets.keys {
            let observed = try rows.inspect(Key<Intent>(index.namespace, name))
            if request.action == .stop, request.targets[name] == .some(nil),
                case .available(let item) = observed, item.pendingCreation == true, !item.deleting,
                let metadata = try rows.get(projectKey), metadata.id == request.incarnation,
                try rows.membership(of: metadata, named: project)[name] == .vacant
            {
                try rows.checkDisk(item, project: metadata.id, service: name)
                try rows.failUnfinishedStop(request.id, name: name, disk: item.id)
                continue
            }
            guard case .absent = observed,
                try rows.select(
                    """
                    SELECT b.container_id FROM service_bindings b JOIN projects p ON b.project_id=p.id
                    WHERE p.name=? AND b.service=?
                    """,
                    [project, name]
                ).isEmpty
            else { continue }
            guard
                try rows.change(
                    """
                    UPDATE request_members SET outcome='achieved'
                    WHERE request=? AND service=? AND candidate IS NULL AND outcome IS NULL
                    """,
                    [request.id.uuidString, name]
                ) == 1
            else { throw Problem("Vacant target changed") }
            try rows.attest(.vacant, request: request.id, service: name)
        }
    }
}

extension Records {
    fileprivate func failUnfinishedStop(_ id: UUID, name: String, disk: ContainerID) throws {
        guard
            try change(
                """
                UPDATE request_members SET outcome='failed',candidate=?,disk=?,demand='unfinished',detail=?
                WHERE request=? AND service=? AND original IS NULL AND candidate IS NULL AND outcome IS NULL
                """,
                [
                    id.uuidString, disk.description, "Interrupted creation. Run down \(name) to discard it.",
                    id.uuidString, name,
                ]
            ) == 1
        else { throw Problem("Unfinished target changed") }
        try attestFailure(.failed, request: id, service: name)
    }

    /// Promotion and the normal down admission share a transaction. A
    /// lost worker cannot turn a completed abort into an unrequested down.
    fileprivate func bindRemoval(_ request: OperationRequest) throws {
        let declaration = Requests.declaration(request.id)
        guard case .withdrawing(let owner) = try get(declaration) else {
            try insertRequest(request)
            return
        }
        guard let prior = try activeRequest(request.id),
            prior.project == request.project, prior.project == owner.project,
            prior.action == .down, prior.removalIssuer == request.removalIssuer,
            prior.incarnation == request.incarnation, prior.targets == request.targets,
            prior.expectedRevisions == request.expectedRevisions, prior.expires == request.expires,
            DecisionSelection(prior) == DecisionSelection(request),
            WithdrawalAdmission.coversProject(request.command),
            try get(Key<TransactionID>("aborts", request.project)) == nil,
            try select("SELECT 1 FROM network_windows WHERE operation=?", [owner.id.description]).isEmpty
        else { throw Problem("Unconfirmed withdrawal before deletion") }
        try saveEvidence(Requests.request(request.id), request)
        try saveEvidence(declaration, nil)
    }

    fileprivate func insertRequest(_ request: OperationRequest) throws {
        try change(
            """
            INSERT INTO requests(id,project,incarnation,action,deadline)
            VALUES(?,?,NULLIF(?,''),?,?)
            """,
            [
                request.id.uuidString, request.project, request.incarnation?.description ?? "",
                request.action.rawValue, String(request.expires.timeIntervalSince1970),
            ]
        )
        for (name, original) in request.targets {
            try change(
                """
                INSERT INTO request_members(request,service,original) VALUES(?,?,NULLIF(?,''))
                """,
                [request.id.uuidString, name, original?.description ?? ""]
            )
        }
        try saveEvidence(Requests.request(request.id), request)
    }
}

extension ContainerFiles {
    func pendingWithdrawal(_ key: DecisionRetry, in rows: Records) throws -> RemoteAbort {
        guard project == key.project, let request = try rows.activeRequest(key.operation),
            case .withdrawing(let owner) = try rows.get(Requests.declaration(key.operation)),
            DecisionRetry(request: request, transaction: owner.id) == key
        else { throw UnknownDecision(transaction: key.transaction) }
        try validateWithdrawal(request, owner: owner, in: rows)
        return owner
    }

    fileprivate func validateWithdrawal(
        _ request: OperationRequest,
        owner: RemoteAbort,
        in rows: Records
    ) throws {
        try requireExhaustedWithdrawal(owner, in: rows)
        let membership = try self.membership(in: rows)
        guard request.action == .down, WithdrawalAdmission.coversProject(request.command),
            request.project == owner.project, request.incarnation == membership?.id,
            membership == nil || membership?.id == owner.declaration,
            Set(membership?.services.keys.map { $0 } ?? []) == Set(request.targets.keys),
            request.expires > Date()
        else { throw Problem("Withdrawal selection changed") }
        for (name, target) in request.targets {
            guard let target, membership?[name].id == target,
                let intent = try rows.get(Key<Intent>(index.namespace, name)),
                intent.id == target, intent.commandRevision == request.expectedRevisions[name]
            else { throw Problem("Withdrawal member changed: \(name)") }
        }
    }
}

extension LocalStorage {
    /// A new command may settle the same durable decision. It cannot
    /// redirect that decision or authorize another launch.
    func pendingDecisionRetry(_ command: any CommandInput) throws -> DecisionRetry? {
        guard let selection = DecisionSelection(command) else { return nil }
        let file = try files(project: command.project, service: "recovery")
        let operations = try file.outstandingOperations()
        if let operation = operations.first(where: { !$0.canRetryConfirmation }),
            let id = operation.requestID, let request = try pendingRequest(id),
            DecisionSelection(request) == selection,
            try file.cleanupExhausted(operation.change.id)
        {
            return DecisionRetry(request: request, transaction: operation.change.id)
        }
        if let abort = try file.pendingAbort(), try file.cleanupExhausted(abort) {
            let anchor = try ContainerFiles(home: home, project: command.project, service: "recovery")
            if let prior = try anchor.db.read({ try $0.get(anchor.abortRequest) }),
                DecisionSelection(prior) == selection
            {
                return DecisionRetry(request: prior, transaction: abort)
            }
        }
        guard operations.isEmpty, let release = try file.pendingRelease(),
            try file.cleanupExhausted(release.id), try file.projectIdentity() == nil
        else { return nil }
        return try Database(home: home).read { rows in
            for row in try rows.select(
                "SELECT id FROM requests WHERE project=? AND terminal=0 AND action='down'",
                [command.project]
            ) {
                guard let id = UUID(uuidString: row[0]), let request = try rows.activeRequest(id),
                    DecisionSelection(request) == selection,
                    try rows.ownsRelease(release, request: request)
                else { continue }
                return DecisionRetry(request: request, transaction: release.id)
            }
            return nil
        }
    }

    /// The peer owns a prepare, but there was no local deletion request.
    /// Record the new full selection before any manual withdrawal can leave.
    func admitWithdrawal(_ admission: WithdrawalAdmission) throws {
        let request = admission.request
        let owner = admission.owner
        let files = try ContainerFiles(home: home, project: request.project, service: "withdrawal")
        try files.db.update { rows in
            try files.validateWithdrawal(request, owner: owner, in: rows)
            try rows.insertRequest(request)
            try rows.saveEvidence(Requests.declaration(request.id), .withdrawing(owner))
        }
    }

    /// A wakeup cannot identify the decision by project name alone.
    /// Read the request and its original peer claim in one snapshot.
    func pendingWithdrawal(_ key: DecisionRetry) throws -> RemoteAbort {
        let files = try ContainerFiles(home: home, project: key.project, service: "withdrawal")
        return try files.db.read { try files.pendingWithdrawal(key, in: $0) }
    }

    /// A valid request may have no participant to open a candidate or stop
    /// group. Recheck the entire selected range before certifying absence.
    func admitVacantSelection(_ request: OperationRequest) throws {
        let names: Set<String>
        switch request.command {
        case .project(let action, nil, let selected) where request.action == action:
            names = Set(selected)
        case .down(let selected, _) where request.action == .down:
            names = Set(selected)
        case .lifecycle(let action, _) where request.action == action:
            names = [request.service]
        default: throw Problem("Invalid vacant selection")
        }
        let cleanup = request.action == .down || request.action == .stop
        guard cleanup || (names.isEmpty && (request.action == .start || request.action == .restart)),
            names == Set(request.targets.keys), request.targets.values.allSatisfy({ $0 == nil }),
            request.dependencies.isEmpty, request.expectedRevisions.isEmpty
        else { throw Problem("Missing operation targets") }

        let files = try ContainerFiles(home: home, project: request.project, service: "admission")
        let retiring = names.isEmpty && request.action == .down
        let images = try ImageRemovalJournal.Intake.observe(request, in: home)
        try files.db.commit { rows in
            let current = try files.membership(in: rows)
            guard current?.id == request.incarnation || (request.action == .down && current == nil),
                request.expires > Date()
            else { throw Problem("Vacant selection expired or replaced") }
            if names.isEmpty {
                guard current?.services.isEmpty != false, try rows.keys(files.index.namespace).isEmpty,
                    try request.action != .down || rows.get(files.retirement) == nil
                else { throw Problem("Project still in use") }
            }
            try files.admit(request, images: images, in: rows)
            if retiring {
                try NetworkReservationStore(files).retire(expected: request.incarnation, in: rows)
                if let release = try rows.get(files.retirement) {
                    guard release.owner == request.incarnation else {
                        throw Problem("Empty project release owner changed")
                    }
                    try rows.saveEvidence(Requests.declaration(request.id), .waiting(release))
                } else {
                    try rows.saveEvidence(Requests.declaration(request.id), .notRequired)
                }
            }
            guard
                try rows.select(
                    """
                    SELECT service FROM request_members WHERE request=? AND outcome IS NOT 'achieved'
                      AND NOT (outcome IS 'failed' AND demand IS 'unfinished')
                    """,
                    [request.id.uuidString]
                ).isEmpty
            else { throw Problem("Selected service is no longer vacant") }
        } verify: { rows, _ in
            let accepted = try rows.select("SELECT id FROM requests WHERE id=?", [request.id.uuidString])
            return .compare(accepted, prior: [], next: [[request.id.uuidString]])
        }
    }

    func pendingRequest(_ id: UUID) throws -> OperationRequest? {
        try Database(home: home).read { rows in
            try rows.activeRequest(id)
        }
    }

    func operationInventory() throws -> OperationInventory {
        try Database(home: home).read { rows in
            let keys = try rows.select(
                """
                SELECT id FROM requests WHERE terminal=0
                UNION SELECT key FROM records WHERE namespace='operation-requests'
                """
            )
            var inventory = OperationInventory()
            for row in keys {
                let key = row[0]
                guard let id = UUID(uuidString: key), id.uuidString == key else {
                    inventory.issues[key] = Problem("Invalid operation ID: \(String(reflecting: key))")
                    continue
                }
                switch try rows.inspectRequest(id) {
                case .available(let request):
                    inventory.pending[id] = OperationInventory.Pending(request)
                case .damaged(let problem): inventory.issues[key] = problem
                case .absent: inventory.issues[key] = Problem("Missing operation request: \(key)")
                }
            }
            return inventory
        }
    }

    func result(_ id: UUID) throws -> OperationResult? {
        try Database(home: home).read { try $0.operationResult(id) }
    }

    func progress(_ id: UUID) throws -> OperationProgress? {
        try Database(home: home).read { rows in
            guard let result = try rows.operationResult(id) else { return nil }
            let members = try rows.select(
                """
                SELECT service, coalesce(original, disk)
                FROM request_receipts
                WHERE request=? AND outcome='achieved'
                  AND (original IS NOT NULL OR (demand='create' AND kind='published' AND disk IS NOT NULL))
                """,
                [id.uuidString]
            )
            var completed = Set<ContainerID>()
            for member in members {
                guard result.outcomes[member[0]] == .achieved, let raw = UUID(uuidString: member[1]),
                    completed.insert(ContainerID(raw)).inserted
                else { throw Problem("Invalid completed owner") }
            }
            let terminal = try rows.activeRequest(id) == nil
            return OperationProgress(achieved: completed, terminalCode: terminal ? result.code : nil)
        }
    }

    func verifyForegroundPublication(_ id: UUID, identities: [String: UUID]) throws {
        let services = Set(identities.keys)
        try Database(home: home).read { rows in
            guard let request = try rows.activeRequest(id), request.id == id,
                case .foregroundUp = request.command, !services.isEmpty,
                request.foregroundOwners == identities,
                Set(request.targets.keys) == services, try rows.hasMatchingReceipts(id)
            else { throw Problem("Missing foreground request") }
            let published = try rows.select(
                """
                SELECT m.service FROM request_members m JOIN requests r ON r.id=m.request
                WHERE m.request=? AND r.terminal=0 AND r.project=? AND r.action='up'
                    AND m.outcome='achieved' AND m.candidate IS NOT NULL AND m.disk IS NOT NULL
                ORDER BY m.service
                """,
                [id.uuidString, request.project]
            )
            guard published == services.sorted().map({ [$0] }) else {
                throw Problem("Incomplete foreground publication")
            }
        }
    }

    func capture(_ id: UUID, response: OperationResponse?) throws -> OperationResult? {
        try Database(home: home).update { rows in
            if let previous = try rows.operationResult(id) {
                guard response == nil else { throw Problem("Operation already recorded") }
                return previous
            }
            guard let request = try rows.activeRequest(id) else { return nil }
            try rows.projectResult(request, presentation: response)
            return try rows.operationResult(id)
        }
    }
}


extension Records {
    /// No reader may treat a damaged or half-written admission as a vacancy.
    func activeRequest(_ id: UUID) throws -> OperationRequest? {
        switch try inspectRequest(id) {
        case .available(let request): return request
        case .absent: return nil
        case .damaged(let issue): throw issue
        }
    }

    fileprivate func inspectRequest(_ id: UUID) throws -> Inspection<OperationRequest> {
        let header = try select(
            "SELECT project,action,coalesce(incarnation,'') FROM requests WHERE id=? AND terminal=0",
            [id.uuidString]
        )
        let detail = try inspect(Requests.request(id))
        guard case .available(let request) = detail else {
            if !header.isEmpty, try data(Requests.request(id)) == nil {
                return .damaged(Problem("Missing operation request: \(id)"))
            }
            return detail
        }
        let targets = try select(
            "SELECT service,coalesce(original,'') FROM request_members WHERE request=? ORDER BY service",
            [id.uuidString]
        )
        let expected = request.targets.sorted { $0.key < $1.key }.map {
            [$0.key, $0.value?.description ?? ""]
        }
        let deadline = request.expires.timeIntervalSince1970
        guard request.id == id, deadline.isFinite,
            try select(
                "SELECT id FROM requests WHERE id=? AND deadline=?",
                [id.uuidString, String(deadline)]
            ) == [[id.uuidString]],
            header == [[request.project, request.action.rawValue, request.incarnation?.description ?? ""]],
            targets == expected, try hasMatchingReceipts(id)
        else { return .damaged(Problem("Operation identity changed: \(id)")) }
        if request.action == .stop {
            for (name, target) in request.targets {
                guard let target else { continue }
                if case .damaged(let issue) = try inspect(StoppedOwner.key(target)) {
                    return .damaged(Problem("Stop \(id)/\(name): \(issue)"))
                }
            }
        }
        return detail
    }

    private func waitingForRelease(_ id: UUID) throws -> Bool {
        let row = try select(
            "SELECT action,project,coalesce(incarnation,'') FROM requests WHERE id=?",
            [id.uuidString]
        )
        guard let header = row.first else { throw Problem("Missing operation header") }
        guard header[0] == Action.down.rawValue else { return false }
        guard let outcome = try get(Requests.declaration(id)) else {
            throw Problem("Missing declaration outcome for \(id)")
        }
        let pending = try get(Key<SubnetRelease>("retiring-subnets", header[1]))
        switch outcome {
        case .withdrawing: return false
        case .notRequired:
            guard pending == nil || pending?.owner?.description != header[2] else {
                throw Problem("Unconfirmed declaration release")
            }
            return false
        case .waiting(let release), .released(let release):
            guard (release.owner?.description ?? "") == header[2],
                (pending == release) == (outcome == .waiting(release))
            else { throw Problem("Declaration release evidence changed") }
            return pending == release
        }
    }

    /// A presentation alone cannot prove completion. Check its target
    /// set against the independent per-owner rows on every external read.
    fileprivate func operationResult(_ id: UUID) throws -> OperationResult? {
        guard let value = try get(Requests.result(id)) else { return nil }
        let header = try select(
            "SELECT terminal FROM requests WHERE id=? AND revision>0",
            [id.uuidString]
        )
        let members = try select(
            """
            SELECT service,coalesce(outcome,'pending') FROM request_members
            WHERE request=? ORDER BY service
            """,
            [id.uuidString]
        )
        let expected = value.outcomes.sorted { $0.key < $1.key }.map { [$0.key, $0.value.rawValue] }
        let pending =
            try value.outcomes.values.contains(.pending)
            || (members.isEmpty && waitingForRelease(id))
        if case .withdrawing = try get(Requests.declaration(id)), value.code != 1 {
            throw Problem("Withdrawal cannot prove project deletion")
        }
        guard members == expected, header == [[pending ? "0" : "1"]], try hasMatchingReceipts(id),
            value.waits?.allSatisfy({ value.outcomes[$0.service] == .pending }) != false,
            value.code != 0 || (!pending && value.outcomes.values.allSatisfy({ $0 == .achieved }))
        else { throw Problem("Unverified operation result: \(id)") }
        if pending {
            guard try activeRequest(id) != nil else { throw Problem("Missing pending operation") }
        } else {
            guard try get(Completion.key(id))?.matches(id, in: self) == true else {
                throw Problem("Unverified terminal operation: \(id)")
            }
        }
        return value
    }

    private func matchesDependencies(
        _ request: OperationRequest,
        service: String,
        in membership: ProjectMembership
    ) -> Bool {
        request.dependencies(for: service).allSatisfy { membership[$0.key] == .assigned($0.value) }
    }

    // A restoration candidate has no command of its own. Revalidate the
    // original request even when its first candidate is already gone.
    func checkRestartRequest(
        _ owner: Intent,
        source: String,
        service: String,
        project: String,
        membership: ProjectMembership
    ) throws {
        guard
            let request = try originalRestart(
                owner,
                source: source,
                service: service,
                project: project,
                incarnation: membership.id
            )
        else { return }
        guard matchesDependencies(request, service: service, in: membership) else {
            throw Problem("Restart dependencies changed: \(service)")
        }
    }

    func originalRestart(
        _ owner: Intent,
        source: String,
        service: String,
        project: String,
        incarnation: ProjectID
    ) throws -> OperationRequest? {
        guard let head = owner.head, head.revision > 0, head.operation.description == source else {
            throw Problem("Missing or superseded restart head: \(service)")
        }
        // Internal admissions have no CLI request. An absent pointer alone
        // cannot turn a recorded stop or a terminal request into one of them.
        guard let id = head.restartRequest else {
            guard
                try select(
                    "SELECT 1 FROM request_members WHERE candidate=? AND service=?",
                    [source, service]
                ).isEmpty
            else { throw Problem("Restart request identity missing: \(service)") }
            return nil
        }
        guard let request = try activeRequest(id), request.id == id, request.action == .restart,
            request.project == project, request.incarnation == incarnation,
            request.targets[service] == owner.id, request.expectedRevisions[service] == head.revision - 1,
            try select(
                """
                SELECT m.disk FROM request_members m JOIN requests r ON r.id=m.request
                WHERE r.id=? AND r.project=? AND r.incarnation=? AND r.action='restart' AND r.terminal=0
                  AND m.candidate=? AND m.service=? AND m.original=m.disk
                  AND m.demand IN ('replace','launch')
                  AND (m.outcome IS NULL OR m.outcome='pending')
                """,
                [id.uuidString, project, incarnation.description, source, service]
            ) == [[owner.id.description]]
        else { throw Problem("Restart request no longer pending: \(service)") }
        return request
    }

    func checkLaunchRequest(
        _ spec: ProjectIntent,
        tx: TransactionID,
        target: CandidateMember,
        membership: ProjectMembership
    ) throws {
        guard let id = spec.operation else { return }
        guard let request = try activeRequest(id), request.id == id, request.action == spec.action,
            request.incarnation == nil || request.incarnation == membership.id,
            matchesDependencies(request, service: target.name, in: membership),
            try select(
                """
                SELECT m.disk FROM request_members m JOIN requests r ON r.id=m.request
                WHERE r.id=? AND r.terminal=0 AND m.candidate=? AND m.service=? AND m.outcome IS NULL
                """,
                [id.uuidString, tx.description, target.name]
            ) == [[target.id.description]]
        else { throw Problem("Launch request superseded") }
    }

    func linkRequest(
        _ id: UUID,
        transaction: TransactionID,
        project: String,
        incarnation: ProjectID,
        intent: ProjectIntent,
        assigned: [String: ContainerID]
    ) throws {
        guard let request = try activeRequest(id), request.id == id,
            request.project == project, request.action == intent.action
        else {
            throw Problem("Missing originating operation")
        }
        if request.action == .up && request.incarnation == nil {
            let bound = try request.assigningProject(incarnation)
            guard
                try change(
                    "UPDATE requests SET incarnation=? WHERE id=? AND incarnation IS NULL AND terminal=0",
                    [incarnation.description, id.uuidString]
                ) == 1
            else { throw Problem("Project assignment changed") }
            try saveEvidence(Requests.request(id), bound)
        }

        for (name, member) in intent.members {
            var prior = member.prior
            if intent.action == .down, request.targets[name] == .some(nil), let disk = prior,
                let current = try get(Key<Intent>("containers/" + project, name)),
                current.id == disk, current.pendingCreation == true || current.deleting
            {
                prior = nil
            }
            guard
                try change(
                    """
                    UPDATE request_members SET candidate=?,disk=NULLIF(?,''),demand=?
                    WHERE request=? AND service=? AND candidate IS NULL AND outcome IS NULL
                    AND coalesce(original,'')=?
                    """,
                    [
                        transaction.description, (assigned[name] ?? member.prior)?.description ?? "",
                        member.demand.rawValue, id.uuidString, name, prior?.description ?? "",
                    ]
                ) == 1
            else { throw Problem("Operation participant changed: \(name)") }
        }
    }

    func requireLinkedTargets(_ id: UUID) throws {
        guard
            try select(
                "SELECT service FROM request_members WHERE request=? AND candidate IS NULL AND outcome IS NULL",
                [id.uuidString]
            ).isEmpty
        else { throw Problem("Missing operation participant") }
    }

    /// A service may outlive its caller. Its candidate cannot detach itself
    /// from the original request by losing the optional forward reference.
    func checkRequestOrigin(_ operation: Operation) throws {
        guard let intent = operation.intent else { return }
        let tx = operation.change.id.description
        let owners = try select("SELECT DISTINCT request FROM request_members WHERE candidate=?", [tx])
        guard let id = intent.operation else {
            guard owners.isEmpty else { throw Problem("Missing candidate request") }
            return
        }
        guard owners == [[id.uuidString]] || (intent.members.isEmpty && owners.isEmpty) else {
            throw Problem("Candidate request changed")
        }
        let expected = try select(
            """
            SELECT m.service,coalesce(m.disk,''),m.demand FROM request_members m
            JOIN requests r ON r.id=m.request
            WHERE m.request=? AND m.candidate=? AND r.project=? AND r.action=? ORDER BY m.service
            """,
            [id.uuidString, tx, operation.change.project, intent.action.rawValue]
        )
        let actual = intent.members.sorted { $0.key < $1.key }.map {
            [
                $0.key, (operation.creating?[$0.key] ?? $0.value.prior)?.description ?? "",
                $0.value.demand.rawValue,
            ]
        }
        guard expected == actual else { throw Problem("Operation result owner changed") }
    }

    /// Publication can precede retirement of the candidate. Preserve
    /// receipts that were already proven by the publishing owner.
    func recordOutcome(of operation: Operation) throws {
        guard let intent = operation.intent else { return }
        let tx = operation.change.id.description
        let published = Set(
            try select(
                "SELECT service FROM operation_participants WHERE operation_id=? AND published=1",
                [tx]
            ).map { $0[0] }
        )
        guard let id = intent.operation else {
            if intent.action == .start { try finishResumedRestarts(operation, published: published) }
            return
        }
        let retained =
            try intent.members.values.contains { $0.demand == .preserve }
            ? activeRequest(id)?.retained : nil
        let retirement = Key<SubnetRelease>("retiring-subnets", operation.change.project)
        let releasing = try operation.change.retireProject && get(retirement)?.id == operation.change.id
        let groupLost =
            intent.action == .up && operation.committed
            && published != Set((operation.launchAttempts ?? [:]).keys)
        for (name, member) in intent.members {
            let outcome: OperationResult.Outcome
            var detail = "Candidate withdrawn before publication"
            // Losing the candidate does not consume an undispatched restart.
            // The original head survives while restoration waits for dependencies.
            if intent.action == .restart, operation.launchAttempts?[name] == nil {
                let key = Key<Intent>("containers/" + operation.change.project, name)
                guard let owner = try get(key), owner.id == member.prior else {
                    throw Problem("Restart owner changed: \(name)")
                }
                if owner.head?.operation != operation.change.id {
                    outcome = .superseded
                } else if owner.restart == .requested(operation.change.id) {
                    outcome = .pending
                } else {
                    outcome = .failed
                }
            } else if !operation.committed {
                outcome = try supersededBeforeDecision(operation, service: name) ? .superseded : .failed
            } else if releasing {
                outcome = .pending
            } else if member.demand == .preserve && member.preserving == nil {
                // An interrupted older decision cannot prove which VM it kept.
                outcome = .failed
                detail = "No preservation evidence for \(operation.change.id)"
            } else if groupLost || (member.demand.starts && !published.contains(name)) {
                outcome = .failed
                detail = "No publication evidence for \(operation.change.id)"
            } else {
                outcome = .achieved
            }
            let changed = try change(
                """
                UPDATE request_members SET outcome=?,
                    detail=CASE WHEN ?='failed' THEN coalesce(detail,?) END
                WHERE request=? AND candidate=? AND service=?
                AND (outcome IS NULL OR outcome='pending')
                """,
                [outcome.rawValue, outcome.rawValue, detail, id.uuidString, tx, name]
            )
            // A partial publication has already written its own receipt.
            if changed == 1, outcome == .achieved {
                let evidence: Achievement
                switch member.demand {
                case .create, .launch, .replace:
                    guard let generation = operation.launchAttempts?[name] else {
                        throw Problem("Missing published generation: \(name)")
                    }
                    evidence = .published(generation.uuidString)
                case .preserve:
                    guard let generation = member.preserving, retained?[name] == generation,
                        let project = operation.change.desired?.id,
                        try hasDelivery(generation, project: project.description, service: name)
                    else { throw Problem("Missing preserved generation: \(name)") }
                    evidence = .preserved
                case .remove: evidence = .removed
                }
                try attest(evidence, request: id, service: name)
            } else if changed == 1, outcome != .pending {
                try attestFailure(outcome, request: id, service: name)
            }
        }
        try refreshResult(id)
    }

    private func supersededBeforeDecision(_ operation: Operation, service: String) throws -> Bool {
        let project = operation.change.project
        if let created = operation.creating?[service] {
            // A reserved name has no assigned command head. Only a stop
            // bound to this reservation can supersede its creation.
            return try !select(
                """
                SELECT 1 FROM request_members m JOIN requests r ON r.id=m.request
                WHERE r.project=? AND r.action='stop' AND m.demand='withdraw'
                    AND m.service=? AND m.disk=? AND m.disk=m.original
                """,
                [project, service, created.description]
            ).isEmpty
        }
        guard let prior = operation.intent?.members[service]?.prior,
            let revision = operation.launchRevisions?[service],
            let current = try get(Key<Intent>("containers/" + project, service)),
            current.id == prior, current.commandRevision > revision
        else { return false }
        return current.head?.operation != operation.change.id
    }

    /// Restoration has a new candidate but consumes the original restart.
    /// Only a delivery owned by both can complete the old request.
    private func finishResumedRestarts(_ operation: Operation, published: Set<String>) throws {
        guard let project = operation.change.desired?.id else { throw Problem("No restoration owner") }
        for (name, target) in operation.localTargets ?? [:] {
            let deliveries = try select(
                """
                SELECT source,attempt,state FROM launch_deliveries
                WHERE project_id=? AND service=? AND container_id=? AND candidate=? AND reason='restart'
                    AND state!='unsent'
                """,
                [project.description, name, target.description, operation.change.id.description]
            )
            guard let delivery = deliveries.first else { continue }
            guard deliveries.count == 1,
                !operation.committed
                    || (delivery[2] == "started"
                        && operation.launchAttempts?[name]?.uuidString == delivery[1])
            else { throw Problem("Restart delivery changed: \(name)") }
            try settleRestart(
                delivery[0],
                service: name,
                target: target,
                outcome: operation.committed && published.contains(name) ? .achieved : .failed,
                attempt: delivery[1]
            )
        }
    }

    func supersedeRestart(_ owner: Intent, service: String) throws {
        guard owner.restart != nil, let head = owner.head else { return }
        try settleRestart(
            head.operation.description,
            service: service,
            target: owner.id,
            outcome: .superseded
        )
    }

    private func settleRestart(
        _ source: String,
        service: String,
        target: ContainerID,
        outcome: OperationResult.Outcome,
        attempt: String? = nil
    ) throws {
        let updated = try select(
            """
            UPDATE request_members SET outcome=?,
                detail=CASE WHEN ?='failed' THEN 'Replacement was not published' END
            WHERE candidate=? AND service=? AND original=? AND disk=original AND outcome='pending'
            AND request IN (SELECT id FROM requests WHERE action='restart' AND terminal=0)
            RETURNING request
            """,
            [outcome.rawValue, outcome.rawValue, source, service, target.description]
        )
        guard let row = updated.first else { return }
        guard let id = UUID(uuidString: row[0]) else { throw Problem("Invalid restart owner") }
        if outcome == .achieved {
            guard let attempt else { throw Problem("Missing restart generation") }
            try attest(.published(attempt), request: id, service: service)
        } else {
            try attestFailure(outcome, request: id, service: service)
        }
        try refreshResult(id)
    }

    func observePublication(_ op: Operation, service: String, target: ContainerID) throws {
        guard let request = op.intent?.operation else { return }
        guard
            try change(
                """
                UPDATE request_members SET outcome='achieved'
                WHERE request=? AND service=? AND candidate=? AND disk=?
                    AND (outcome IS NULL OR outcome='pending')
                """,
                [request.uuidString, service, op.change.id.description, target.description]
            ) == 1
        else { throw Problem("Unexpected publication for \(service)") }
        guard let attempt = op.launchAttempts?[service] else { throw Problem("Missing published generation") }
        try attest(.published(attempt.uuidString), request: request, service: service)
        try refreshResult(request)
    }

    fileprivate func ownsRelease(_ release: SubnetRelease, request: OperationRequest) throws -> Bool {
        guard request.action == .down, request.incarnation == release.owner else { return false }
        if request.targets.isEmpty {
            return try get(Requests.declaration(request.id)) == .waiting(release)
        }
        let rows = try select(
            """
            SELECT service FROM request_members WHERE request=? AND candidate=? AND demand='remove'
              AND outcome='pending' AND disk IS NOT NULL AND (original IS NULL OR original=disk)
            """,
            [request.id.uuidString, release.id.description]
        )
        return !rows.isEmpty && Set(rows.map { $0[0] }).isSubset(of: request.targets.keys)
    }

    func resolveDeclaration(_ proof: ReleaseCompletion) throws {
        let vacant = try select(
            """
            SELECT r.id FROM requests r
            WHERE r.project=? AND r.terminal=0 AND r.action='down' AND coalesce(r.incarnation,'')=?
                AND NOT EXISTS (SELECT 1 FROM request_members m WHERE m.request=r.id)
            """,
            [proof.project, proof.release.owner?.description ?? ""]
        )
        for row in vacant {
            guard let id = UUID(uuidString: row[0]), id.uuidString == row[0],
                case .available(let request) = try inspectRequest(id), request.targets.isEmpty,
                request.incarnation == proof.release.owner,
                try get(Requests.declaration(id)) == .waiting(proof.release)
            else { throw Problem("Unverified empty project release") }
            try saveEvidence(Requests.declaration(id), .released(proof.release))
            if let previous = try get(Requests.result(id)) {
                try projectResult(request, presentation: nil, previous: previous)
            }
        }
        let tx = proof.release.id.description
        let requests = try select(
            """
            SELECT DISTINCT m.request FROM request_members m JOIN requests r ON r.id=m.request
            WHERE m.candidate=? AND r.project=? AND r.action='down' AND r.terminal=0
            AND m.outcome='pending'
            """,
            [tx, proof.project]
        )
        for row in requests {
            guard let id = UUID(uuidString: row[0]) else { throw Problem("Invalid request owner") }
            let released = try select(
                """
                UPDATE request_members SET outcome='achieved' WHERE request=? AND candidate=? AND outcome='pending'
                RETURNING service
                """,
                [row[0], tx]
            )
            for member in released { try attest(.released, request: id, service: member[0]) }
            try refreshResult(id)
        }
    }

    private func refreshResult(_ id: UUID) throws {
        // Validate the entire set after the last participant write, including
        // the initial response window before any result has been projected.
        guard try hasMatchingReceipts(id) else { throw Problem("Unverified operation receipt: \(id)") }
        guard let previous = try get(Requests.result(id)), previous.outcomes.values.contains(.pending) else {
            return
        }
        guard let request = try activeRequest(id) else { throw Problem("Missing pending request") }
        try projectResult(request, presentation: nil, previous: previous)
    }

    private func failUnboundRemoval(_ request: OperationRequest) throws -> Bool {
        guard request.action == .down,
            case .withdrawing = try get(Requests.declaration(request.id))
        else { return false }
        for name in request.targets.keys {
            guard
                try change(
                    """
                    UPDATE request_members SET candidate=request,disk=original,demand='withdraw',outcome='failed',
                        detail='Withdrawal interrupted. Retry down.'
                    WHERE request=? AND service=? AND candidate IS NULL AND outcome IS NULL
                    """,
                    [request.id.uuidString, name]
                ) == 1
            else { throw Problem("Unexpected deletion participant") }
            try attestFailure(.failed, request: request.id, service: name)
        }
        return true
    }

    fileprivate func projectResult(
        _ request: OperationRequest,
        presentation: OperationResponse?,
        previous: OperationResult? = nil
    ) throws {
        let id = request.id
        let unbound = try failUnboundRemoval(request)
        let rows = try select(
            """
            SELECT service,coalesce(original,''),coalesce(outcome,'pending'),coalesce(detail,'')
            FROM request_members WHERE request=? ORDER BY service
            """,
            [id.uuidString]
        )
        var remaining = request.targets
        var outcomes = [String: OperationResult.Outcome]()
        for row in rows {
            guard let original = remaining.removeValue(forKey: row[0]),
                row[1] == (original?.description ?? ""),
                let outcome = OperationResult.Outcome(rawValue: row[2])
            else { throw Problem("Foreign or duplicate result target") }
            outcomes[row[0]] = outcome
        }
        guard remaining.isEmpty else { throw Problem("Missing operation target") }
        guard try hasMatchingReceipts(id) else { throw Problem("Unverified operation receipt: \(id)") }
        if !outcomes.isEmpty, previous?.outcomes == outcomes { return }

        let pending =
            try outcomes.values.contains(.pending)
            || (outcomes.isEmpty && waitingForRelease(id))
        let failed = unbound || outcomes.values.contains(.failed) || outcomes.values.contains(.superseded)
        // After owner loss the journal can prove publication, but never
        // successful log delivery to a vanished foreground client.
        let interrupted: Bool
        switch request.command {
        case .foregroundUp:
            if let presentation, presentation.code == 0 {
                guard let issued = request.foregroundSession, presentation.completedSession == issued,
                    let members = presentation.identities, request.foregroundOwners == members,
                    Set(members.keys) == Set(request.targets.keys)
                else { throw Problem("Missing foreground delivery evidence") }
            }
            interrupted =
                presentation?.completedSession == nil
                || presentation?.completedSession != request.foregroundSession
        case .down(let selected, let mode):
            let receipt = ImageCleanupReceipt(
                request: id,
                project: request.project,
                selected: selected,
                mode: mode
            )
            interrupted = try get(receipt.key) != receipt
            if !pending && !interrupted { try put(receipt.key, nil) }
        default:
            interrupted = false
        }
        let derived: Int32 = failed ? 1 : pending ? 2 : interrupted ? 1 : 0
        // A CLI error (for example image cleanup) can accompany a completed
        // resource. It cannot turn a missing receipt into success.
        // A transient wait is meaningful only while its owner still owes work.
        let response = presentation.flatMap { $0.code == 2 && !pending ? nil : $0 }
        let code = response.flatMap { $0.code == 0 ? nil : $0.code } ?? derived
        let summary = rows.map { "\($0[0]) \($0[2])\n" }.joined()
        let failures = rows.filter { $0[2] == "failed" && !$0[3].isEmpty }
            .map { "\($0[0]): \($0[3])\n" }.joined()
        let waits = (response?.diagnostics?.waits ?? previous?.waits ?? []).filter {
            outcomes[$0.service] == .pending
        }
        let currentError = response.map { value in
            guard let diagnostics = value.diagnostics else { return value.stderr }
            return diagnostics.failures.map { $0 + "\n" }.joined()
        }
        let detail: String
        if unbound {
            detail = "Withdrawal interrupted before deletion. Retry down.\n"
        } else if !failures.isEmpty, currentError?.isEmpty != false {
            detail = failures
        } else if interrupted, !pending, case .down = request.command {
            detail =
                presentation?.stderr.isEmpty == false
                ? (presentation?.stderr ?? "")
                : "Image cleanup was not confirmed. Retry down --rmi.\n"
        } else {
            // A presentation belongs to exactly one revision. Rebuild later
            // revisions from the durable outcomes, never from old CLI text.
            detail = currentError ?? (interrupted ? "Operation interrupted.\n" : "")
        }
        let result = OperationResult(
            code: code,
            stdout: response?.stdout ?? summary,
            stderr: detail + waits.map { $0.line + "\n" }.joined(),
            identities: presentation?.identities ?? previous?.identities,
            outcomes: outcomes,
            waits: waits
        )

        guard
            try change(
                "UPDATE requests SET revision=revision+1,terminal=? WHERE id=? AND terminal=0",
                [pending ? "0" : "1", id.uuidString]
            ) == 1
        else { throw Problem("Result already final") }
        try saveEvidence(Requests.result(id), result)
        if !pending {
            let proof = try Completion(request, in: self)
            guard try proof.matches(id, in: self) else { throw Problem("Invalid terminal operation") }
            try saveEvidence(Completion.key(id), proof)
            try saveEvidence(Requests.request(id), nil)
        }
    }
}


/// Confirmation of VM absence and return of the last allocation can arrive
/// in either order. The original stop group joins these observations.
extension Records {
    private struct StoppedOwner: Codable, Equatable {
        let request: UUID
        let group: TransactionID
        let owner: Owner
        let target: ContainerID

        static func key(_ target: ContainerID) -> Key<Self> {
            Key("stopped-allocations", target.description)
        }
    }

    // A reserved name has no assigned stop group or durable VM yet. Its
    // original disk UID remains the witness after withdrawal frees the name.
    func bindWithdrawalStops(_ request: UUID, group: TransactionID, targets: [String: ContainerID]) throws {
        for (name, id) in targets {
            guard
                try change(
                    """
                    UPDATE request_members SET candidate=?,disk=original,demand='withdraw'
                    WHERE request=? AND service=? AND original=? AND candidate IS NULL AND outcome IS NULL
                    """,
                    [group.description, request.uuidString, name, id.description]
                ) == 1
            else { throw Problem("Withdrawal stop target changed") }
        }
    }

    /// Both the physical owner and the network cancellation must have
    /// been settled. A later incarnation cannot supply either observation.
    func observeWithdrawalStops(project: String) throws {
        let pending = try select(
            """
            SELECT m.request,m.service,m.disk FROM request_members m JOIN requests r ON r.id=m.request
            JOIN projects p ON p.name=r.project AND p.id=r.incarnation
            WHERE r.project=? AND r.action='stop' AND r.terminal=0 AND m.demand='withdraw'
              AND m.original=m.disk AND (m.outcome IS NULL OR m.outcome='pending')
              AND EXISTS (
                SELECT 1 FROM request_members c JOIN requests u ON u.id=c.request
                WHERE u.action='up' AND u.project=r.project AND c.service=m.service
                  AND c.disk=m.original AND c.demand='create' AND c.outcome='superseded'
              )
              AND NOT EXISTS (SELECT 1 FROM containers WHERE id=m.disk)
              AND NOT EXISTS (SELECT 1 FROM operations WHERE project_id=p.id AND record_key=p.name)
              AND NOT EXISTS (SELECT 1 FROM records WHERE namespace='aborts' AND key=p.name)
            """,
            [project]
        )
        for row in pending {
            guard let id = UUID(uuidString: row[0]), let spec = try activeRequest(id),
                spec.id == id, spec.action == .stop, spec.project == project,
                let target = spec.targets[row[1]] ?? nil, target.description == row[2],
                try change(
                    """
                    UPDATE request_members SET outcome='achieved'
                    WHERE request=? AND service=? AND disk=? AND demand='withdraw'
                    """,
                    row
                ) == 1
            else { throw Problem("Withdrawal stop receipt changed") }
            try attest(.withdrawn, request: id, service: row[1])
            try refreshResult(id)
        }
    }

    func checkDeferredStop(
        _ request: UUID,
        project: String,
        incarnation: ProjectID,
        group: TransactionID,
        service: String,
        target: ContainerID
    ) throws {
        guard case .available(let spec) = try inspectRequest(request),
            spec.project == project, spec.incarnation == incarnation, spec.action == .stop,
            spec.targets[service] == .some(target),
            try select(
                """
                SELECT disk FROM request_members
                WHERE request=? AND candidate=? AND service=? AND original=disk AND demand='stop'
                  AND (outcome IS NULL OR outcome='pending')
                """,
                [request.uuidString, group.description, service]
            ) == [[target.description]]
        else { throw Problem("Unverified deferred stop: \(project)/\(service)") }
    }

    func bindStop(
        _ request: UUID?,
        group: TransactionID,
        project: String,
        targets: [String: ContainerID]
    ) throws {
        for (name, target) in targets {
            try supersedeStopResult(project: project, name: name, target: target)
        }
        // Emergency stops remain possible if request registration failed.
        guard let request else { return }
        guard let spec = try activeRequest(request) else { throw Problem("Missing stop request") }
        guard spec.project == project, spec.action == .stop, spec.id == request else {
            throw Problem("Foreign stop request")
        }
        for (name, target) in targets {
            guard spec.targets[name] == .some(target),
                try change(
                    """
                    UPDATE request_members SET candidate=?,disk=original,demand='stop'
                    WHERE request=? AND service=? AND original=? AND candidate IS NULL
                    """,
                    [group.description, request.uuidString, name, target.description]
                ) == 1
            else { throw Problem("Stop request target changed") }
        }
    }

    func supersedeStopResult(project: String, name: String, target: ContainerID) throws {
        let pending = try select(
            """
            SELECT m.request FROM request_members m JOIN requests r ON r.id=m.request
            WHERE r.action='stop' AND r.project=? AND r.terminal=0 AND m.service=? AND m.disk=?
            AND m.demand='stop' AND (m.outcome IS NULL OR m.outcome='pending')
            """,
            [project, name, target.description]
        )
        for row in pending {
            guard let request = UUID(uuidString: row[0]) else { throw Problem("Missing stop owner") }
            try settleStop(request, name: name, target: target, outcome: .superseded)
        }
    }

    /// The VM confirmation and final allocation receipt are successive owners
    /// of the same fact. Neither a missing stop row nor a manual flag proves it.
    func observedStop(_ receipt: StopCompletion, request: UUID) throws -> Bool {
        let owner = receipt.owner
        let rows = try select(
            """
            SELECT coalesce(m.outcome,'pending'),coalesce(c.kind,'')
            FROM requests r JOIN request_members m ON m.request=r.id
            LEFT JOIN request_receipts c ON c.request=m.request AND c.service=m.service
            WHERE r.id=? AND r.action='stop' AND r.project=? AND m.service=?
              AND m.disk=? AND m.original=m.disk AND m.candidate=? AND m.demand='stop'
            """,
            [
                request.uuidString, owner.project, owner.service, receipt.id.description,
                receipt.group.description,
            ]
        )
        guard try hasMatchingReceipts(request) else { return false }
        if rows == [["achieved", "stopped"]] {
            if let result = try operationResult(request) {
                return result.outcomes[owner.service] == .achieved
            }
            return try activeRequest(request) != nil
        }
        guard rows == [["pending", ""]], try activeRequest(request) != nil else { return false }
        let expected = StoppedOwner(request: request, group: receipt.group, owner: owner, target: receipt.id)
        return try get(StoppedOwner.key(receipt.id)) == expected
    }

    func observeStoppedVM(_ receipt: StopCompletion) throws {
        let names = try select(
            """
            SELECT m.request FROM request_members m JOIN requests r ON r.id=m.request
            WHERE r.action='stop' AND r.project=? AND r.terminal=0 AND m.service=? AND m.disk=?
            AND m.candidate=? AND m.demand='stop' AND (m.outcome IS NULL OR m.outcome='pending')
            """,
            [receipt.owner.project, receipt.owner.service, receipt.id.description, receipt.group.description]
        )
        guard let entry = names.first, let request = UUID(uuidString: entry[0]) else { return }
        let proof = StoppedOwner(
            request: request,
            group: receipt.group,
            owner: receipt.owner,
            target: receipt.id
        )
        try saveEvidence(StoppedOwner.key(receipt.id), proof)
        try observeStopRelease(receipt.id)
    }

    func observeStopRelease(_ target: ContainerID) throws {
        guard let proof = try get(StoppedOwner.key(target)), proof.target == target else { return }
        let key = Key<Intent>("containers/" + proof.owner.project, proof.owner.service)
        guard let intent = try get(key), intent.id == target, intent.manuallyStopped,
            intent.networkRelease == nil, try allocation(for: target) == nil
        else { return }
        // A speculative start advances the head before it can fail. The
        // original stop owns this receipt until activation or a superseding
        // command settles it and removes the proof in the same transaction.
        let owner = proof.owner
        guard let project = try get(Key<ProjectMetadata>("projects", owner.project)),
            try membership(of: project, named: owner.project)[owner.service] == .assigned(target)
        else { throw Problem("Stop allocation owner changed") }
        try checkDeferredStop(
            proof.request,
            project: owner.project,
            incarnation: project.id,
            group: proof.group,
            service: owner.service,
            target: target
        )
        try settleStop(proof.request, name: proof.owner.service, target: target, outcome: .achieved)
    }

    private func settleStop(
        _ request: UUID,
        name: String,
        target: ContainerID,
        outcome: OperationResult.Outcome
    ) throws {
        guard
            try change(
                """
                UPDATE request_members SET outcome=? WHERE request=? AND service=? AND disk=? AND demand='stop'
                AND (outcome IS NULL OR outcome='pending')
                """,
                [outcome.rawValue, request.uuidString, name, target.description]
            ) == 1
        else { throw Problem("Stop receipt changed") }
        if outcome == .achieved {
            try attest(.stopped, request: request, service: name)
        } else {
            try attestFailure(outcome, request: request, service: name)
        }
        try saveEvidence(StoppedOwner.key(target), nil)
        try refreshResult(request)
    }
}
