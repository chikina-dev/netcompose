import Domain
import Foundation
import Lifecycle

private struct AuthorizedRemoval: RetirementIdentity {
    let id: ContainerID
    let storage: StorageIdentity

    fileprivate init(_ intent: Intent) {
        id = intent.id
        storage = intent.storage
    }
}


/// The name can be reused after this record and the removal of the name index commit together.
struct DiskRetirement: Codable, Equatable, Sendable, RetirementManifest {
    let project: String
    let service: String
    let id: ContainerID
    let projectID: ProjectID
    let operation: TransactionID
    let storage: StorageIdentity
    var attempts: RecoveryAttempts
    var issue: String?
    var quarantined = false
    var movePending: Bool?
    var configurationDigest: Data?
    private(set) var configuration: FileIdentity?
    private(set) var logs: [String: FileIdentity] = [:]

    static let namespace = "retired-disks"
    var key: Key<Self> { Key(Self.namespace, id.description) }

    func owns(_ other: DiskRetirement) -> Bool {
        id == other.id && operation == other.operation && storage == other.storage
            && configurationDigest == other.configurationDigest && logs == other.logs
            && configuration == other.configuration
            && projectID == other.projectID && project == other.project && service == other.service
    }

    func verify(in folder: URL) throws {
        guard try StorageIdentity(in: folder) == storage else { throw Problem("Replaced retirement disk") }
        try verifyConfiguration(in: folder)
    }

    func verifyConfiguration(in folder: URL) throws {
        let url = folder.appendingPathComponent("config.json")
        guard try FileIdentity(url, type: S_IFREG) == configuration else {
            throw Problem("Replaced retirement configuration")
        }
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
        guard config.projectID == projectID, config.id == id,
            try config.matches(configurationDigest),
            config.project == project, config.service == service
        else { throw Problem("Retirement configuration changed") }
    }

    enum Location: Equatable { case live, trash, absent }

    private func logFiles(in folder: URL) throws -> [String: FileIdentity] {
        var files = [String: FileIdentity]()
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
        where name == "stdout.log" || name == "stderr.log" {
            files[name] = try FileIdentity(folder.appendingPathComponent(name), type: S_IFREG)
        }
        return files
    }

    /// Bind optional log files to the transfer before releasing the service
    /// name. A later purge can see a subset after interrupted unlink.
    mutating func recordLocation(in root: URL) throws -> Location {
        let live = root.appendingPathComponent(id.description)
        let trash = root.appendingPathComponent(".deleting-\(id)")
        let folder = try ContainerFiles.isDirectory(live) ? live : trash
        configuration = try FileIdentity(folder.appendingPathComponent("config.json"), type: S_IFREG)
        logs = try logFiles(in: folder)
        return try location(in: root)
    }

    /// Before the move is acknowledged there must be exactly one intact
    /// copy. Afterward only the verified trash or its absence is legal.
    func location(in root: URL) throws -> Location {
        let live = root.appendingPathComponent(id.description)
        let trash = root.appendingPathComponent(".deleting-\(id)")
        guard try ContainerFiles.isDirectory(root),
            try !ContainerFiles.isDirectory(root.appendingPathComponent(".creating-\(id)"))
        else { throw Problem("Missing or conflicting retirement storage") }

        if movePending == true {
            let source = try ContainerFiles.isDirectory(live)
            guard try ContainerFiles.isDirectory(trash) != source else {
                throw Problem("Ambiguous disk location")
            }
            let folder = source ? live : trash
            try verify(in: folder)
            try RetiredDisk.verifyContents(of: folder, expected: storage)
            if try logFiles(in: folder) != logs { throw Problem("Retirement logs changed") }
            return source ? .live : .trash
        }

        let decision = DeletionDecision(self)
        guard try decision.resume(in: root).verifyTrash() else { return .absent }
        let names = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        for (name, identity) in try logFiles(in: trash) where logs[name] != identity {
            throw Problem("Replaced retirement log: \(name)")
        }
        if names.contains("config.json") {
            try verifyConfiguration(in: trash)
        } else if !names.isEmpty {
            throw Problem("Missing retirement configuration")
        }
        return .trash
    }

    func confirmAbsence(in root: URL) throws -> RemovedDisk {
        let decision = DeletionDecision(self)
        return try decision.resume(in: root).confirmAbsence()
    }

    fileprivate var evidence: [String] {
        [
            projectID.description, project, service, operation.description,
            storage.directory.storageKey, storage.disk.storageKey, movePending == true ? "0" : "1",
            logs["stdout.log"]?.storageKey ?? "", logs["stderr.log"]?.storageKey ?? "",
            configuration?.storageKey ?? "",
        ]
    }

    fileprivate var window: [String] {
        [String(attempts.started), attempts.deadlineValue, quarantined ? "1" : "0"]
    }

    var description: String {
        let status = quarantined ? "Quarantined" : (attempts.exhausted ? "Retries exhausted" : "Pending")
        return "\(project)/\(service) \(id): \(status) disk removal, \(issue ?? "awaiting cleanup")"
    }
}


// An intent and its disk describe the same side of the transfer. Membership
// is the independent evidence that a published container no longer owns it.
extension Records {
    func requireUnassigned(_ id: ContainerID, in project: ProjectMetadata) throws {
        guard project.inventory?.containers.values.contains(id) != true,
            project.state.containers?.values.contains(id) != true
        else { throw Problem("Refusing to retire a disk still assigned to its project: \(id)") }
    }

    func authorizeRemoval(
        _ intent: Intent,
        for files: ContainerFiles
    ) throws -> (project: ProjectMetadata, operation: TransactionID) {
        guard intent.deleting, let operation = intent.deletionID,
            try get(files.index) == intent, let project = try get(files.projectKey),
            project.inventory != nil || intent.pendingCreation == true
        else { throw Problem("Missing or stale removal decision for \(files.service)") }
        try checkDisk(intent, project: project.id, service: files.service)
        guard
            try select(
                "SELECT container_id FROM service_bindings WHERE container_id=? AND reservation IS NULL",
                [intent.id.description]
            ).isEmpty
        else { throw Problem("Disk is still bound") }
        try requireUnassigned(intent.id, in: project)
        return (project, operation)
    }

    func insertReceipt(_ entry: DiskRetirement) throws {
        try change(
            """
            INSERT INTO retirements(id,project_id,project,service,operation_id,directory,disk,moved,stdout_log,stderr_log,configuration_file,
                                    purge_count,purge_due,quarantined)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,nullif(?,''),?)
            """,
            [entry.id.description] + entry.evidence + entry.window
        )
    }

    func checkReceipt(_ target: DiskRetirement) throws {
        guard try matchesReceipt(target) else { throw Problem("Conflicting retirement ownership") }
    }

    func matchesReceipt(_ target: DiskRetirement) throws -> Bool {
        guard (0...StorageLifecycle.retryDelays.count).contains(target.attempts.started) else {
            return false
        }
        let evidence = try select(
            """
            SELECT project_id,project,service,operation_id,directory,disk,moved,stdout_log,stderr_log,configuration_file
            FROM retirements WHERE id=? AND purge_count=? AND purge_due IS nullif(?,'') AND quarantined=?
            """,
            [target.id.description] + target.window
        )
        guard evidence == [target.evidence] else { return false }
        return try select(
            """
            SELECT id FROM containers WHERE id=? UNION ALL
            SELECT container_id FROM disks WHERE container_id=? OR directory=? OR disk=?
            UNION ALL SELECT key FROM records WHERE namespace='staged-disks' AND key=?
            """,
            [
                target.id.description, target.id.description, target.storage.directory.storageKey,
                target.storage.disk.storageKey, target.id.description,
            ]
        ).isEmpty
    }

    func bindsReceipt(_ target: DiskRetirement) throws -> Bool {
        let id = target.id.description
        return try select(
            "SELECT key FROM records WHERE namespace=? AND retirement_id=?",
            [DiskRetirement.namespace, id]
        ) == [[id]]
    }

    fileprivate func authorizeRetry(_ target: DiskRetirement, under permit: DiskReclamationPermit) throws {
        switch permit.origin {
        case .scheduled: throw Problem("Missing explicit removal")
        case .transfer(let key):
            guard target.resourceKey == key, target.attempts == RecoveryAttempts(), !target.quarantined
            else { throw Problem("Initial removal already dispatched") }
        case .command(let id, let issuer):
            guard let request = try activeRequest(id), request.removalIssuer == issuer,
                request.action == .down, request.project == target.project,
                request.coversRemoval(of: target.service)
            else { throw Problem("Unverified disk retry") }
        }
    }

    fileprivate func authorizePurge(_ target: DiskRetirement) throws {
        guard let current = try get(target.key), current.owns(target) else {
            throw Problem("Retirement owner changed")
        }
        guard try bindsReceipt(current) else { throw Problem("Retirement binding changed") }
        try checkReceipt(current)
        if let project = try get(Key<ProjectMetadata>("projects", target.project)) {
            try requireUnassigned(target.id, in: project)
        }
    }

    fileprivate func finishRetirement(_ target: DiskRetirement, removed: borrowing RemovedDisk) throws {
        guard target.movePending != true, removed.id == target.id, removed.storage == target.storage else {
            throw Problem("Unverified retirement completion")
        }
        try replace(target.key, matching: target, with: nil)
        guard try change("DELETE FROM retirements WHERE id=?", [target.id.description]) == 1 else {
            throw Problem("Retirement receipt changed")
        }
    }

    /// The release of a service and the receipt for its old disk are indivisible.
    func transfer(_ retired: DiskRetirement, from intent: Intent) throws {
        let id = retired.id.description
        let index = Key<Intent>("containers/" + retired.project, retired.service)
        guard try get(index) == intent, intent.id == retired.id, intent.storage == retired.storage else {
            throw Problem("Retirement target changed")
        }
        try checkDisk(intent, project: retired.projectID, service: retired.service)
        try insertReceipt(retired)
        try put(retired.key, retired)
        try saveEvidence(LogCheckpoint.key(retired.id), nil)
        try put(index, nil)

        try change("DELETE FROM service_bindings WHERE container_id=?", [id])
        if intent.pendingCreation == true {
            try change("DELETE FROM operation_participants WHERE live_id=? AND role='create'", [id])
        }
        try change(
            "UPDATE operation_participants SET live_id=NULL,role='retired' WHERE operation_id=? AND live_id=? AND role='delete'",
            [retired.operation.description, id]
        )
        guard try change("DELETE FROM disks WHERE container_id=?", [id]) == 1,
            try change("DELETE FROM containers WHERE id=?", [id]) == 1
        else { throw Problem("Missing physical owner for retirement") }
        try checkReceipt(retired)
        if intent.pendingCreation == true { try observeWithdrawalStops(project: retired.project) }
    }
}


extension ContainerFiles {
    /// A withdrawal may have stopped before rename. Transfer its exact
    /// identity first so all further attempts belong to the same disk.
    func transferInterruptedRemoval(matching target: ContainerID) throws -> RetiredDiskKey? {
        guard let intent = try db.read({ try $0.get(index) }), intent.deleting else { return nil }
        guard intent.id == target else { throw Problem("Interrupted disk owner changed") }
        return try commitRetirement(intent, pendingMove: true).resourceKey
    }

    @discardableResult
    func commitRetirement(_ intent: Intent, pendingMove: Bool = false) throws -> DiskRetirement {
        try DiskExclusion.withLock(intent.id) {
            let (owner, operation) = try db.read { try $0.authorizeRemoval(intent, for: self) }
            var retired = DiskRetirement(
                project: project,
                service: service,
                id: intent.id,
                projectID: owner.id,
                operation: operation,
                storage: intent.storage,
                attempts: intent.removalAttempts ?? RecoveryAttempts(),
                movePending: true,
                configurationDigest: intent.configurationDigest
            )
            let location = try retired.recordLocation(in: root)
            guard location == .trash || (pendingMove && location == .live) else {
                throw Problem("Cannot confirm disk retirement: \(intent.id)")
            }
            if location == .trash { retired.movePending = nil }
            return try db.update { rows in
                let (metadata, current) = try rows.authorizeRemoval(intent, for: self)
                guard metadata.id == owner.id, operation == current, try rows.get(retired.key) == nil else {
                    throw Problem("Retirement changed")
                }
                try rows.transfer(retired, from: intent)
                if metadata.retiring, try rows.keys(index.namespace).isEmpty {
                    try rows.put(NetworkReservationStore(self).key, nil)
                    try rows.retireProject(projectKey)
                }
                return retired
            }
        }
    }
}


struct RetirementJournal: Sendable {
    let db: Database
    let root: URL
    private let reviewClock: any LifecycleClock

    init(home: URL, clock: any LifecycleClock = ContinuousClock()) {
        reviewClock = clock
        db = Database(home: home)
        root = home.appendingPathComponent("containers")
    }

    func inventory() throws -> RetirementInventory {
        try RetirementInventory.read(in: db, root: root)
    }

    fileprivate func purge(
        _ entry: DiskRetirement,
        automatic: Bool,
        clock: any LifecycleClock = ContinuousClock(),
        authorization: DiskReclamationPermit? = nil
    ) throws {
        try DiskExclusion.withLock(entry.id) {
            guard
                var target = try reserve(
                    entry,
                    automatic: automatic,
                    clock: clock,
                    authorization: authorization
                )
            else { return }
            do {
                if target.movePending == true { target = try moveReserved(target) }
                var phase = try observe(target)
                while try phase.advance(using: { effect in
                    switch effect {
                    case .unlink: try unlink(target)
                    case .forget: try forget(target)
                    }
                }) {}
            } catch {
                try recordFailure(error, for: target)
                throw PendingDiskRemoval(id: target.id, reason: String(describing: error))
            }
        }
    }

    private func validate(_ target: DiskRetirement) throws {
        try db.read { rows in
            try rows.authorizePurge(target)
            guard try rows.get(target.key) == target else { throw Problem("Stale retirement") }
        }
    }

    func move(_ target: DiskRetirement) throws -> DiskRetirement {
        try DiskExclusion.withLock(target.id) { try moveReserved(target) }
    }

    /// A crash after rename leaves a pending move with the old path absent.
    /// Only the matching trash directory can acknowledge that move.
    private func moveReserved(_ target: DiskRetirement) throws -> DiskRetirement {
        guard target.movePending == true else { throw Problem("Stale move request") }
        try validate(target)
        if try target.location(in: root) == .live {
            let decision = DeletionDecision(target)
            _ = try decision.retire(in: root)
        }
        return try acknowledgeMove(target)
    }

    private func acknowledgeMove(_ target: DiskRetirement) throws -> DiskRetirement {
        guard try target.location(in: root) == .trash else { throw Problem("Unverified move") }
        return try db.update { rows in
            try rows.authorizePurge(target)
            var moved = target
            moved.movePending = nil
            guard
                try rows.change(
                    "UPDATE retirements SET moved=1 WHERE id=? AND moved=0",
                    [target.id.description]
                ) == 1
            else { throw Problem("Retirement changed during move") }
            try rows.replace(target.key, matching: target, with: moved)
            return moved
        }
    }

    private func recordFailure(_ error: Error, for target: DiskRetirement) throws {
        // After unlink, preserve the receipt for retrying just the journal DELETE.
        let location = try? target.location(in: root)
        guard location != .absent else { return }
        var failed = target
        failed.issue = String(describing: error)
        failed.quarantined = location == nil
        try replace(target, with: failed)
    }

    func observe(_ target: DiskRetirement) throws -> DiskPurge {
        let current: DiskRetirement? = try db.read { rows in
            guard let item = try rows.get(target.key), item.owns(target),
                try rows.bindsReceipt(item), try rows.matchesReceipt(item)
            else { return nil }
            return item
        }
        guard let current else {
            guard try isForgotten(target.id) else { return .conflict }
            do { _ = try target.confirmAbsence(in: root) } catch { return .conflict }
            return .complete
        }
        guard let location = try? current.location(in: root) else { return .conflict }
        return DiskPurge(journaled: true, live: location == .live, trash: location == .trash)
    }

    private func isForgotten(_ id: ContainerID) throws -> Bool {
        try db.read { rows in
            try rows.select(
                """
                SELECT id FROM retirements WHERE id=? UNION SELECT id FROM containers WHERE id=?
                UNION SELECT key FROM records WHERE namespace='retired-disks' AND key=?
                """,
                [id.description, id.description, id.description]
            ).isEmpty
        }
    }

    private func unlink(_ target: DiskRetirement) throws {
        try validate(target)
        guard target.movePending != true, try target.location(in: root) == .trash else {
            throw Problem("Missing move receipt")
        }
        let decision = DeletionDecision(target)
        let disk = try decision.resume(in: root)
        let removed = try disk.purge(matching: target)
        guard removed.id == target.id else { throw Problem("Retirement identity changed") }
    }

    func claim(_ entry: DiskRetirement, under permit: DiskReclamationPermit) throws -> DiskRetirement? {
        try DiskExclusion.withLock(entry.id) {
            if case .scheduled = permit.origin {
                return try reserve(entry, automatic: true, clock: reviewClock)
            }
            return try reserve(entry, automatic: false, clock: reviewClock, authorization: permit)
        }
    }

    private func reserve(
        _ entry: DiskRetirement,
        automatic: Bool,
        clock: any LifecycleClock,
        authorization: DiskReclamationPermit? = nil
    ) throws -> DiskRetirement? {
        let observed: DiskRetirement? = try db.read { rows in
            guard let current = try rows.get(entry.key) else { return nil }
            try rows.authorizePurge(entry)
            if let authorization { try rows.authorizeRetry(current, under: authorization) }
            return current
        }
        guard var current = observed else {
            guard try isForgotten(entry.id) else { throw Problem("Missing retirement detail: \(entry.id)") }
            _ = try entry.confirmAbsence(in: root)
            return nil
        }
        if automatic && current.quarantined { return nil }
        let prior = current
        let location: DiskRetirement.Location
        do { location = try current.location(in: root) } catch {
            current.quarantined = true
            current.issue = String(describing: error)
            try replace(prior, with: current)
            throw PendingDiskRemoval(id: current.id, reason: String(describing: error))
        }
        // Recheck both paths before recording completion, even when the
        // final automatic unlink spent the last physical attempt.
        if location == .absent {
            do { try forget(current) } catch {
                throw PendingDiskRemoval(id: current.id, reason: String(describing: error))
            }
            return nil
        }
        let now = clock.wallNow
        if automatic, let deadline = current.attempts.retryAt, deadline > now {
            throw PendingDiskRemoval(id: current.id, reason: "Cleanup retry not due")
        }
        // A previous rename can have succeeded without its move receipt.
        // Persist that observation before reserving the remaining unlink.
        if location == .trash, current.movePending == true {
            current = try acknowledgeMove(current)
        }
        let beforeDispatch = current
        if automatic {
            // Waiting for an old VM's writer is not a physical retry. Probe
            // before charging and take the lock again across each effect.
            let name = location == .live ? current.id.description : ".deleting-\(current.id)"
            let disk = root.appendingPathComponent(name).appendingPathComponent("rootfs.ext4")
            var info = stat()
            if lstat(disk.path, &info) == 0 || errno != ENOENT || location == .live {
                do { try current.storage.disk.lockDisk(at: disk).close() } catch {
                    current.issue = String(describing: error)
                    current.attempts.retryAt = now.addingTimeInterval(1)
                    try replace(beforeDispatch, with: current)
                    throw PendingDiskRemoval(id: current.id, reason: String(describing: error))
                }
            }
            current.attempts = try current.attempts.reservingNext()
        }
        if !current.attempts.exhausted {
            let delay = StorageLifecycle.retryDelays[current.attempts.started]
            current.attempts.retryAt = now.addingTimeInterval(Double(delay.components.seconds))
        }
        try replace(beforeDispatch, with: current)
        return current
    }

    private func replace(_ prior: DiskRetirement, with next: DiskRetirement) throws {
        try db.update { rows in
            try rows.authorizePurge(prior)
            guard
                try rows.change(
                    """
                    UPDATE retirements SET purge_count=?,purge_due=nullif(?,''),quarantined=?
                    WHERE id=? AND operation_id=? AND purge_count=? AND purge_due IS nullif(?,'') AND quarantined=?
                    """,
                    next.window + [prior.id.description, prior.operation.description] + prior.window
                ) == 1
            else { throw Problem("Retirement window changed") }
            try rows.replace(prior.key, matching: prior, with: next)
        }
    }

    private func forget(_ target: DiskRetirement) throws {
        let removed = try target.confirmAbsence(in: root)
        try db.update { rows in
            try rows.authorizePurge(target)
            try rows.finishRetirement(target, removed: removed)
        }
    }
}


extension ContainerFiles {
    func removalPhase(_ intent: Intent) throws -> DiskRemoval {
        guard try Self.isDirectory(root) else { throw Problem("Missing storage directory") }
        if try Self.isDirectory(root.appendingPathComponent(".creating-\(intent.id)")) {
            return .conflict
        }
        return try DiskRemoval(
            deleting: intent.deleting,
            live: Self.isDirectory(root.appendingPathComponent(intent.id.description)),
            moved: Self.isDirectory(root.appendingPathComponent(".deleting-\(intent.id)"))
        )
    }

    func retire(_ intent: Intent, expected: Record? = nil) throws {
        var operation = try RetirementOperation(self, intent: intent, expected: expected)
        while try operation.advance() {}
        guard let pending = operation.retired else { return }

        do {
            let journal = RetirementJournal(home: home, clock: reviewClock)
            try journal.purge(pending, automatic: pending.attempts != RecoveryAttempts(), clock: reviewClock)
        } catch let failure as PendingDiskRemoval {
            throw failure
        } catch {
            throw PendingDiskRemoval(id: intent.id, reason: String(describing: error))
        }
    }
}


struct RetirementOperation {
    private let files: ContainerFiles
    private let input: DiskRemoval.Input
    private var intent: Intent
    private(set) var phase: DiskRemoval
    private(set) var retired: DiskRetirement?

    init(_ files: ContainerFiles, intent: Intent, expected: Record?) throws {
        guard try files.db.read({ try $0.get(files.index) }) == intent,
            let stored = try files.inspect().record, stored.id == intent.id,
            expected == nil || stored == expected
        else { throw Problem("Removal owner changed") }

        self.files = files
        self.intent = intent
        self.input = expected == nil ? .resume : .remove
        self.phase = try files.removalPhase(intent)
    }

    mutating func advance() throws -> Bool {
        var nextPhase = phase
        let performed = try nextPhase.advance(input) { effect in
            switch effect {
            case .recordDeletion:
                var next = intent
                next.deleting = true
                next.deletionID = TransactionID()
                try files.db.update { rows in
                    guard let metadata = try rows.get(files.projectKey), intent.pendingCreation == true else {
                        throw Problem(
                            "Only an unfinished creation can be withdrawn without a committed removal"
                        )
                    }
                    try rows.requireUnassigned(intent.id, in: metadata)
                    if let candidate = try files.projectOperation(in: rows),
                        candidate.creating?[files.service] == intent.id, candidate.intent != nil
                    {
                        try rows.checkOperation(candidate, key: files.operation.name, project: metadata.id)
                        guard
                            try rows.select(
                                "SELECT withdrawing FROM operations WHERE id=? AND committed=0",
                                [candidate.change.id.description]
                            ) == [["1"]]
                        else { throw Problem("Active creation still owns the disk") }
                    }
                    try rows.replace(files.index, matching: intent, with: next)
                }
                intent = next

            case .moveDisk:
                try DiskExclusion.withLock(intent.id) {
                    let approved = try files.db.read { rows -> AuthorizedRemoval in
                        _ = try rows.authorizeRemoval(intent, for: files)
                        return AuthorizedRemoval(intent)
                    }
                    let decision = DeletionDecision(approved)
                    _ = try decision.retire(in: files.root)
                }

            case .transferOwnership:
                retired = try files.commitRetirement(intent)
            }
        }
        phase = nextPhase
        return performed
    }
}


extension DiskRetirement {
    var resourceKey: RetiredDiskKey {
        RetiredDiskKey(
            owner: Owner(project: project, service: service),
            project: projectID,
            id: id,
            operation: operation
        )
    }
}


extension RetirementJournal: DiskReclamation {
    func inventoryForCleanup() throws -> [PendingRetirement] {
        let inventory = try inventory()
        return inventory.verified.map { item in
            let conflict = inventory.conflicts[item.id]
            let receiptOnly = inventory.absent.contains(item.id) && !item.quarantined
            let eligible = conflict == nil && !item.quarantined && !item.attempts.exhausted
            let delay = eligible ? StorageLifecycle.retryDelays[item.attempts.started] : nil
            return PendingRetirement(
                key: item.resourceKey,
                description: conflict.map { "\(item.id): Quarantined disk removal, \($0)" }
                    ?? item.description,
                retryDelay: receiptOnly ? .seconds(1) : delay,
                retryAt: receiptOnly ? nil : item.attempts.retryAt
            )
        }
    }

    func reclaim(_ key: RetiredDiskKey, under permit: DiskReclamationPermit) throws {
        switch permit.origin {
        case .scheduled:
            try reclaim(key, automatic: true, clock: reviewClock)
        case .transfer(let original):
            guard key == original else { throw Problem("Stale transfer") }
            try reclaim(key, automatic: false, clock: reviewClock, authorization: permit)
        case .command:
            try reclaim(key, automatic: false, clock: reviewClock, authorization: permit)
        }
    }

    private func reclaim(
        _ key: RetiredDiskKey,
        automatic: Bool,
        clock: any LifecycleClock = ContinuousClock(),
        authorization: DiskReclamationPermit? = nil
    ) throws {
        let entry: DiskRetirement? = try db.read { rows in
            let detail = Key<DiskRetirement>(DiskRetirement.namespace, key.id.description)
            switch try rows.inspect(detail) {
            case .available(let item):
                guard item.resourceKey == key else { throw Problem("Disk retirement changed: \(key.id)") }
                return item
            case .damaged(let error):
                throw error
            case .absent:
                // The previous worker may already have forgotten the receipt.
                guard
                    try rows.select(
                        "SELECT id FROM retirements WHERE id=? UNION SELECT id FROM containers WHERE id=?",
                        [key.id.description, key.id.description]
                    ).isEmpty
                else { throw Problem("Missing retirement detail: \(key.id)") }
                return nil
            }
        }
        if let entry {
            try purge(entry, automatic: automatic, clock: clock, authorization: authorization)
        } else {
            guard try ContainerFiles.isDirectory(root),
                try !ContainerFiles.isDirectory(root.appendingPathComponent(".creating-\(key.id)")),
                try !ContainerFiles.isDirectory(root.appendingPathComponent(key.id.description)),
                try !ContainerFiles.isDirectory(root.appendingPathComponent(".deleting-\(key.id)"))
            else { throw Problem("Missing retirement detail: \(key.id)") }
        }
    }
}


extension ContainerFiles {
    /// Physical witnesses are collected before the project write. Keep the
    /// selected UIDs locked until the transaction has rechecked every owner.
    func updateRetirements(
        _ transaction: TransactionID?,
        withdrawing: Bool,
        write: (Records, [String: DiskRetirement]) throws -> Void
    ) throws {
        guard let transaction else { return try db.update { try write($0, [:]) } }
        let (targets, projectID) = try db.read { rows in
            let key = try operationKey(transaction, in: rows)
            guard let op = try rows.get(key), op.change.id == transaction, !op.committed,
                op.change.project == project, let owner = op.change.desired?.id
            else { throw Problem("Stale retirement transaction") }
            try rows.checkOperation(op, key: key.name, project: owner)
            return (withdrawing ? (op.creating ?? [:]) : op.deleting, owner)
        }
        try DiskExclusion.withLocks(Array(targets.values)) {
            let intents = try db.read { rows in
                var values = [String: Intent]()
                for (name, id) in targets {
                    guard let intent = try rows.get(Key<Intent>(index.namespace, name)) else { continue }
                    guard intent.id == id else { throw Problem("Retirement target changed") }
                    try rows.checkDisk(intent, project: projectID, service: name)
                    values[name] = intent
                }
                return values
            }
            var observed = [String: DiskRetirement]()
            for (name, intent) in intents {
                var receipt = DiskRetirement(
                    project: project,
                    service: name,
                    id: intent.id,
                    projectID: projectID,
                    operation: withdrawing ? (intent.deletionID ?? transaction) : transaction,
                    storage: intent.storage,
                    attempts: withdrawing
                        ? (intent.removalAttempts ?? RecoveryAttempts()) : RecoveryAttempts(),
                    movePending: true,
                    configurationDigest: intent.configurationDigest
                )
                let location = try receipt.recordLocation(in: root)
                guard
                    location == .live
                        || (location == .trash && intent.pendingCreation == true
                            && intent.deleting && intent.deletionID != nil)
                else { throw Problem("Conflicting retirement directory") }
                observed[name] = receipt
            }
            try db.update { rows in
                for name in targets.keys {
                    guard try rows.get(Key<Intent>(index.namespace, name)) == intents[name] else {
                        throw Problem("Retirement target changed")
                    }
                }
                try write(rows, observed)
            }
        }
    }
}


extension Records {
    /// A cold withdrawal can hand off only disks still reserved by the
    /// failed creation. Existing members and earlier retirements stay put.
    func withdrawCreations(
        _ operation: Operation,
        project: ProjectID,
        observed: [String: DiskRetirement]
    ) throws {
        guard !operation.committed, let creating = operation.creating else { return }
        let name = operation.change.project
        let transaction = operation.change.id
        guard let metadata = try get(Key<ProjectMetadata>("projects", name)), metadata.id == project else {
            throw Problem("Creation project changed")
        }
        let membership = try membership(of: metadata, named: name)
        for (service, id) in creating {
            let key = Key<Intent>("containers/" + name, service)
            guard let intent = try get(key) else {
                guard
                    try select("SELECT container_id FROM disks WHERE container_id=?", [id.description])
                        .isEmpty
                else {
                    throw Problem("Missing creation owner: \(service)")
                }
                continue
            }
            guard intent.id == id, intent.pendingCreation == true,
                intent.deleting == (intent.deletionID != nil),
                membership[service] == .reserved(transaction, id)
            else { throw Problem("Creation reservation changed: \(service)") }

            try requireUnassigned(id, in: metadata)
            guard let receipt = observed[service], receipt.id == id, receipt.projectID == project,
                receipt.storage == intent.storage, receipt.operation == (intent.deletionID ?? transaction)
            else { throw Problem("Creation location changed: \(service)") }
            try transfer(receipt, from: intent)
        }
    }
}
