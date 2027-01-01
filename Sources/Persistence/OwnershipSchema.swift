import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A new home starts empty. Never infer ownership or delivery rights from
/// incomplete tables or convert an unrecognized database in place.
extension Records {
    // SQLite stores the original statements without the trailing semicolons.
    // Pin the released DDL, including constraints and partial indexes. A
    // projection of known columns alone cannot detect a damaged writer layout.
    private static let schema = [ownership, operationJournal, payloads].joined(separator: "\n")
    private static let definitions = Set(
        schema.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    )

    private func requireCurrentLayout() throws {
        let rows = try select(
            "SELECT sql FROM sqlite_master WHERE type IN ('table','index') AND sql IS NOT NULL"
        )
        guard Self.definitions.isSubset(of: Set(rows.map { $0[0] })) else {
            throw Problem("Missing or changed metadata schema")
        }
    }

    var hasCurrentLayout: Bool { (try? requireCurrentLayout()) != nil }

    func installOwnershipSchema() throws {
        if hasCurrentLayout { return }
        try execute("BEGIN EXCLUSIVE")
        do {
            // A second connection may have installed the layout while we waited.
            if !hasCurrentLayout {
                guard try select("SELECT name FROM sqlite_master LIMIT 1").isEmpty
                else { throw Problem("Unsupported or incomplete metadata layout") }
                try execute(Self.schema)
                try requireCurrentLayout()
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private static let absenceColumn =
        "absence_epoch TEXT CHECK(absence_epoch IS NULL OR (state='reserved' AND length(absence_epoch)=36))"

    private static let launchReason = """
        CREATE UNIQUE INDEX launch_reason ON launch_deliveries(container_id,reason,source)
            WHERE state!='unsent'
        """

    private static let deliveries = """
        CREATE TABLE launch_deliveries(
            attempt TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL, service TEXT NOT NULL,
            container_id TEXT NOT NULL, revision TEXT NOT NULL, candidate TEXT,
            reason TEXT NOT NULL CHECK(reason IN ('activation','restart','policy','retry','replacement')),
            source TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('reserved','started','unsent')),
            previous_generation TEXT, \(absenceColumn)
        );
        \(launchReason);
        """

    private static let networkWindows = """
        CREATE TABLE network_windows(
            project TEXT NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('abort','subnets')),
            operation TEXT NOT NULL, attempts INTEGER NOT NULL CHECK(attempts BETWEEN 0 AND 3),
            due REAL, peer TEXT,
            PRIMARY KEY(project,kind), UNIQUE(operation,kind),
            CHECK(attempts NOT IN (1,2) OR due IS NOT NULL),
            CHECK(attempts!=3 OR due IS NULL),
            CHECK(peer IS NULL OR kind='abort')
        );
        """

    private static let ownership = """
        \(networkWindows)
        CREATE TABLE projects(
            id TEXT PRIMARY KEY NOT NULL, name TEXT UNIQUE NOT NULL,
            revision INTEGER NOT NULL CHECK(revision >= 0)
        );
        CREATE TABLE operations(
            id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
            record_key TEXT UNIQUE NOT NULL, committed INTEGER NOT NULL CHECK(committed IN (0,1)),
            foreground INTEGER NOT NULL DEFAULT 0 CHECK(foreground IN (0,1)),
            withdrawing INTEGER NOT NULL DEFAULT 0 CHECK(withdrawing=0 OR (withdrawing=1 AND committed=0)),
            resource_revision INTEGER NOT NULL DEFAULT 0 CHECK(resource_revision>=0),
            decision_count INTEGER NOT NULL DEFAULT -1 CHECK(decision_count BETWEEN -1 AND 3),
            decision_due REAL,
            network_status TEXT CHECK(network_status IS NULL OR json_valid(network_status)),
            CHECK((decision_count BETWEEN 0 AND 2) = (decision_due IS NOT NULL)),
            UNIQUE(project_id,id)
        );
        CREATE TABLE containers(
            id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
            service TEXT NOT NULL,
            \(authorityColumns), UNIQUE(project_id,service,id)
        );
        \(hostHistory)
        \(deliveries)
        CREATE TABLE launch_dependencies(
            container_id TEXT NOT NULL, origin TEXT NOT NULL CHECK(origin IN ('restart','vm')),
            source TEXT NOT NULL, service TEXT NOT NULL, dependency_id TEXT NOT NULL,
            PRIMARY KEY(container_id,origin,source,service),
            UNIQUE(container_id,origin,source,dependency_id)
        );
        CREATE TABLE retry_windows(
            container_id TEXT NOT NULL, generation TEXT NOT NULL,
            earliest REAL NOT NULL, remaining INTEGER NOT NULL CHECK(remaining>=0),
            attempts INTEGER NOT NULL CHECK(attempts>=0), PRIMARY KEY(container_id,generation)
        );
        CREATE TABLE service_bindings(
            project_id TEXT NOT NULL, service TEXT NOT NULL, container_id TEXT NOT NULL UNIQUE,
            reservation TEXT,
            PRIMARY KEY(project_id,service),
            FOREIGN KEY(project_id,service,container_id)
                REFERENCES containers(project_id,service,id) ON DELETE RESTRICT,
            FOREIGN KEY(project_id,reservation) REFERENCES operations(project_id,id) ON DELETE RESTRICT
        );
        CREATE TABLE disks(
            container_id TEXT PRIMARY KEY NOT NULL REFERENCES containers(id) ON DELETE RESTRICT,
            directory TEXT UNIQUE NOT NULL, disk TEXT UNIQUE NOT NULL,
            manual_stop INTEGER NOT NULL CHECK(manual_stop IN (0,1))
        );
        CREATE TABLE operation_participants(
            operation_id TEXT NOT NULL, project_id TEXT NOT NULL, service TEXT NOT NULL,
            role TEXT NOT NULL CHECK(role IN ('create','member','delete','retired')),
            container_id TEXT NOT NULL, live_id TEXT, attempt TEXT,
            published INTEGER NOT NULL DEFAULT 0 CHECK(published=0 OR (published=1 AND attempt IS NOT NULL)),
            observed_revision INTEGER NOT NULL DEFAULT 0 CHECK(observed_revision>=0),
            resource_status TEXT,
            CHECK((observed_revision=0 AND resource_status IS NULL) OR
                  (observed_revision>0 AND resource_status IS NOT NULL AND json_valid(resource_status))),
            PRIMARY KEY(operation_id,service),
            FOREIGN KEY(project_id,operation_id) REFERENCES operations(project_id,id) ON DELETE RESTRICT,
            FOREIGN KEY(project_id,service,live_id)
                REFERENCES containers(project_id,service,id) ON DELETE RESTRICT,
            CHECK((role='retired' AND live_id IS NULL) OR
                  (role!='retired' AND live_id IS NOT NULL AND live_id=container_id))
        );
        CREATE INDEX participant_owner ON operation_participants(live_id) WHERE live_id IS NOT NULL;
        CREATE TABLE retirements(
            id TEXT PRIMARY KEY NOT NULL, project_id TEXT NOT NULL, project TEXT NOT NULL,
            service TEXT NOT NULL, operation_id TEXT NOT NULL,
            directory TEXT UNIQUE NOT NULL, disk TEXT UNIQUE NOT NULL,
            moved INTEGER NOT NULL CHECK(moved IN (0,1)),
            stdout_log TEXT NOT NULL, stderr_log TEXT NOT NULL, configuration_file TEXT NOT NULL,
            purge_count INTEGER NOT NULL CHECK(purge_count BETWEEN 0 AND 3), purge_due REAL,
            quarantined INTEGER NOT NULL CHECK(quarantined IN (0,1))
        );
        """


    // Payloads that share the same update unit stay together. Independent
    // journals (e.g. network receipts) survive the removal of their owner.
    private static let payloads = """
        CREATE TABLE records(
            namespace TEXT NOT NULL, key TEXT NOT NULL, value BLOB NOT NULL,
            project_id TEXT REFERENCES projects(id) ON DELETE RESTRICT,
            container_id TEXT REFERENCES disks(container_id) ON DELETE RESTRICT,
            operation_id TEXT REFERENCES operations(id) ON DELETE RESTRICT,
            retirement_id TEXT REFERENCES retirements(id) ON DELETE RESTRICT,
            PRIMARY KEY(namespace,key),
            CHECK(namespace NOT IN ('projects','stops') OR project_id IS NOT NULL),
            CHECK(namespace NOT LIKE 'containers/%' OR container_id IS NOT NULL),
            CHECK(namespace!='unpublished-logs' OR container_id IS NOT NULL),
            CHECK(namespace!='operations' OR operation_id IS NOT NULL),
            CHECK(namespace!='retired-disks' OR retirement_id IS NOT NULL)
        );
        CREATE INDEX project_records ON records(project_id,namespace) WHERE project_id IS NOT NULL;
        CREATE INDEX container_records ON records(container_id,namespace) WHERE container_id IS NOT NULL;
        CREATE INDEX operation_records ON records(operation_id) WHERE operation_id IS NOT NULL;
        CREATE INDEX retirement_records ON records(retirement_id) WHERE retirement_id IS NOT NULL;
        """

    private static let payloadSelection = """
        SELECT namespace,key,value,
            CASE WHEN namespace IN ('projects','reservations','stops')
                THEN (SELECT id FROM projects WHERE name=key) END,
            CASE WHEN namespace LIKE 'containers/%' THEN
                (SELECT c.id FROM containers c JOIN projects p ON p.id=c.project_id
                 JOIN disks d ON d.container_id=c.id WHERE p.name=substr(namespace,12) AND c.service=key)
                WHEN namespace IN ('unpublished-logs','pending-exits','allocations') THEN key END,
            CASE WHEN namespace='operations' THEN (SELECT id FROM operations WHERE record_key=key) END,
            CASE WHEN namespace='retired-disks' THEN key END
        """

    static let storePayload = """
        INSERT OR REPLACE INTO records
        \(payloadSelection) FROM (SELECT ? AS namespace, ? AS key, ? AS value)
        """
}
