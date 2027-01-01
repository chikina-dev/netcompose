import Domain
import Foundation
@_spi(Persistence) import Lifecycle

/// This is the entire storage surface used by the executable.
package struct ServiceHome: Sendable {
    private let home: URL

    package init(_ home: URL) { self.home = home }

    package func prepare() throws -> PreparedHome {
        let storage = LocalStorage(home: home)
        return try PreparedHome(
            storage: storage,
            projects: StartupCleanup.run(in: home),
            inherit: storage.startupDecisions
        )
    }

    package func recordShutdown(_ phase: ShutdownPhase) throws {
        try ShutdownHandoff(home: home).record(phase)
    }

    package func hasPendingWork() throws -> Bool {
        let storage = LocalStorage(home: home)
        return storage.durableWork().hasPendingWork
    }
}


struct LocalStorage: LifecycleStorage {
    let home: URL
    private let clock: any LifecycleClock

    init(home: URL, clock: any LifecycleClock = ContinuousClock()) {
        self.home = home
        self.clock = clock
    }

    private var handoff: ShutdownHandoff { ShutdownHandoff(home: home) }

    /// Freeze the indexed decisions before opening admission. Reopening
    /// a damaged project later must not treat live commands as inherited.
    func startupDecisions() throws -> [String: ColdDecisions] {
        try Database(home: home).read { rows in
            let entries = try rows.select(
                """
                SELECT p.name, p.id, coalesce(o.id, ''), coalesce(o.committed, 0)
                FROM projects p LEFT JOIN operations o ON p.id=o.project_id
                WHERE o.id IS NOT NULL OR EXISTS (
                    SELECT 1 FROM records WHERE namespace='aborts' AND key=p.name
                )
                """
            )
            var result = [String: ColdDecisions]()
            for (name, group) in Dictionary(grouping: entries, by: { $0[0] }) {
                guard let first = group.first, let project = UUID(uuidString: first[1]) else { continue }
                var decisions = [TransactionID: Bool]()
                for row in group {
                    guard let transaction = UUID(uuidString: row[2]) else { continue }
                    decisions[TransactionID(transaction)] = row[3] == "1"
                }
                var abort: TransactionID?
                if case .available(let id) = try rows.inspect(Key<TransactionID>("aborts", name)) {
                    abort = id
                }
                result[name] = ColdDecisions.snapshot(
                    project: name,
                    identity: ProjectID(project),
                    decisions: decisions,
                    abort: abort
                )
            }
            return result
        }
    }

    func admissionSnapshot(project: String) throws -> AdmissionSnapshot {
        try snapshot(project: project, includeDecisions: true)
    }

    func stopSnapshot(project: String) throws -> AdmissionSnapshot {
        try snapshot(project: project, includeDecisions: false)
    }

    private func snapshot(project: String, includeDecisions: Bool) throws -> AdmissionSnapshot {
        let anchor = try ContainerFiles(home: home, project: project, service: "admission")
        return try anchor.db.read { rows in
            let membership = try anchor.membership(in: rows)
            let operations = try includeDecisions ? anchor.pendingOperations(in: rows) : []
            var withdrawing = Set<TransactionID>()
            if let membership, !operations.isEmpty {
                let decisions = try rows.select(
                    "SELECT id FROM operations WHERE project_id=? AND withdrawing=1 AND committed=0",
                    [membership.id.description]
                )
                let ids = Set(decisions.map { $0[0] })
                for operation in operations where ids.contains(operation.change.id.description) {
                    withdrawing.insert(operation.change.id)
                }
            }
            var revisions = [String: UInt64]()
            for (name, binding) in membership?.services ?? [:] {
                switch binding {
                case .assigned(let id):
                    let key = Key<Intent>(anchor.index.namespace, name)
                    if case .available(let intent) = try rows.inspect(key), intent.id == id {
                        revisions[name] = intent.commandRevision
                    }
                case .reserved(let transaction, _):
                    revisions[name] = operations.first { $0.change.id == transaction }?.launchRevisions?[name]
                case .vacant: break
                }
            }
            return AdmissionSnapshot(
                membership: membership,
                operations: operations,
                revisions: revisions,
                withdrawing: withdrawing
            )
        }
    }

    func membership(project: String) throws -> ProjectMembership? {
        try files(project: project, service: "admission").membership()
    }

    func inspect(project: String, service: String) throws -> Storage {
        try files(project: project, service: service).inspect()
    }

    func projects() throws -> [String] { try ContainerFiles.projects(in: home) }
    func unindexedStorage() throws -> [String: Problem] { try ContainerFiles.unindexedStorage(in: home) }

    func containerHandoffs() throws -> [ContainerHandoff] {
        try Database(home: home).read { rows in
            var handoffs = [ContainerHandoff]()
            for kind in [ContainerHandoff.Kind.logs, .exit] {
                let namespace = kind == .logs ? "unpublished-logs" : "pending-exits"
                // keys includes the witness even when the payload is gone.
                for key in try rows.keys(namespace) {
                    let identities = try rows.select(
                        """
                        SELECT p.name,c.service FROM containers c JOIN projects p ON p.id=c.project_id
                        WHERE c.id=?
                        """,
                        [key]
                    )
                    let owner = identities.first.map { Owner(project: $0[0], service: $0[1]) }
                    let verified: Bool
                    switch kind {
                    case .logs:
                        verified = (try? rows.get(Key<LogCheckpoint>(namespace, key))) != nil
                    case .exit:
                        verified = rows.hasExitHandoff(key, owner: owner)
                    }
                    handoffs.append(
                        ContainerHandoff(kind, key: key, owner: owner, verified: verified && owner != nil)
                    )
                }
            }
            return handoffs
        }
    }

    func unfinishedDeclarations() throws -> Set<String> {
        try ContainerFiles.unfinishedDeclarations(in: home)
            .union(StartupCleanup.legacyProjects(in: home))
    }

    func dispatchedServices(project: String) throws -> [String] {
        try ContainerFiles.dispatchedServices(in: home, project: project)
    }

    func protectedSubnets(project: String) throws -> Set<String> {
        try NetworkReservationStore(home: home, project: project).protectedSubnets()
    }

    func projectReport(_ project: String) throws -> any ProjectReport {
        try files(project: project, service: "recovery")
    }

    func serviceReports(_ project: String) throws -> [any ServiceReport] {
        try ContainerFiles.existing(in: home, project: project)
    }


    func files(project: String, service: String) throws -> any ManagedStorage {
        try ContainerFiles(home: home, project: project, service: service, reviewClock: clock)
    }

    func existing(project: String) throws -> [any ManagedStorage] {
        try ContainerFiles.existing(in: home, project: project)
    }

    func resumeMigration(project: String) throws {
        try Migration(home: home, project: project).run(automatic: false)
    }

    func discover(project: String) throws -> [any ManagedStorage] {
        try StartupCleanup.classify(in: home, project: project, automatic: true)
    }

    func partition(project: String, excluding blocked: Set<String>) throws -> (any RestrictedInventory)? {
        try StoragePartition.inspect(in: home, project: project, excluding: blocked)
    }

    func repair(project: String, services: Set<String>) throws -> Set<String> {
        try StartupCleanup.repair(in: home, project: project, services: services)
    }

    func requireIndexedStorage(project: String) throws {
        try ContainerFiles.requireIndexedStorage(in: home, project: project)
    }

    func clearReservations(project: String, expected: ProjectID?) throws {
        try NetworkReservationStore.clear(in: home, project: project, expected: expected)
    }


    func pendingShutdown() throws -> ShutdownTarget? { try handoff.current()?.target }
    func beginShutdownRecovery(for expected: ShutdownTarget) throws -> ShutdownTarget? {
        try handoff.beginAutomaticRecovery(matching: expected)?.target
    }

    func includingRetirements(since target: ShutdownTarget) throws -> ShutdownTarget {
        try handoff.includingRetirements(since: target)
    }

    func complete(_ proof: consuming ShutdownCompletion) throws { try handoff.complete(proof) }

    func imageRemovals(project: String) throws -> any ImageRemovals {
        try ImageRemovalJournal(home: home, project: project)
    }

    var disks: any DiskReclamation { RetirementJournal(home: home, clock: clock) }
}


extension ContainerFiles: ManagedStorage {
    var disks: any DiskReclamation { RetirementJournal(home: home, clock: reviewClock) }
    func outstandingOperations() throws -> [any ProjectOperation] { try pendingOperations() }
}
