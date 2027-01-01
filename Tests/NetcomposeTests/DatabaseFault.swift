import Domain
import Foundation
import SQLite3
import TestModel

@testable import Persistence

/// RAISE(ABORT) rolls back the statement, including an AFTER trigger. Loss of
/// a reply after COMMIT is tested separately by terminating the writer.
struct DatabaseFault {
    let fault: RecoveryScenario.Fault
    private let trigger: WriteInterruption

    init?(in home: URL, fault: RecoveryScenario.Fault?, down: Bool = false) throws {
        guard let fault, let write = RecordWrite(fault.effect, down: down) else { return nil }
        self.fault = fault
        trigger = try WriteInterruption(in: home, timing: fault.timing, write: write)
    }

    func remove() throws { try trigger.remove() }
    func observed(_ failure: String) -> Bool { trigger.observed(failure) }
}


private enum RecordWrite {
    case insert(String, key: String? = nil, matching: String? = nil)
    case delete(String, key: String? = nil)

    init?(_ effect: RecoveryScenario.Effect, down: Bool) {
        let row = "CAST(NEW.value AS TEXT)"
        let operation = "EXISTS(SELECT 1 FROM records WHERE namespace = 'operations')"
        func intent(_ filter: String) -> Self {
            .insert("containers/demo", key: "app", matching: filter)
        }

        switch effect {
        case .stopProgress: self = .insert("stops", key: "demo")
        case .stopConfirmed: self = .delete("stops", key: "demo")
        case .abortIntent: self = .insert("aborts", key: "demo")
        case .abortConfirmed: self = .delete("aborts", key: "demo")
        case .reservations: self = .insert("reservations", key: "demo")
        case .subnetConfirmed: self = .delete("retiring-subnets", key: "demo")
        case .forgetDisk: self = down ? .delete("retired-disks") : .delete("containers/demo", key: "app")
        case .finish: self = .delete("operations")

        case .admission, .decide:
            let flag = effect == .decide ? 1 : 0
            self = .insert("operations", matching: "json_extract(\(row), '$.committed') = \(flag)")
        case .inventory:
            self = .insert(
                "projects",
                key: "demo",
                matching: "json_type(\(row), '$.inventory') IS NOT NULL AND \(operation)"
            )

        case .stopIntent: self = intent("json_extract(\(row), '$.manuallyStopped') = 1")
        case .registerDisk: self = intent("json_extract(\(row), '$.pendingCreation') = 1")
        case .deletingRecord:
            self = down ? .insert("retired-disks") : intent("json_extract(\(row), '$.deleting') = 1")
        case .restartIntent: self = intent("json_type(\(row), '$.restart.requested') IS NOT NULL")
        case .dispatch: self = intent("json_type(\(row), '$.restart.dispatched') IS NOT NULL")
        case .resolveRestart: self = intent("json_type(\(row), '$.restart') IS NULL AND NOT \(operation)")
        case .activateRecord:
            self = intent(
                """
                json_extract(\(row), '$.manuallyStopped') = 0
                AND json_type(\(row), '$.restart') IS NULL
                AND json_type(\(row), '$.pendingCreation') IS NULL
                AND \(operation)
                """
            )
        case .inspect, .reset, .prepare, .attach, .activate, .commit, .abort, .detach, .release,
            .restore, .declare, .unpack, .launch, .stop, .advance:
            return nil
        }
    }

    init(_ point: StorageScenario.Point) {
        switch point {
        case .plan, .publish:
            let flag = point == .publish ? 1 : 0
            self = .insert(
                "migration",
                key: "demo",
                matching: "json_extract(CAST(NEW.value AS TEXT), '$.switched') = \(flag)"
            )
        case .project: self = .insert("projects", key: "demo")
        case .container: self = .insert("containers/demo", key: "app")
        case .reservations: self = .insert("reservations", key: "demo")
        case .cleanup: self = .delete("migration", key: "demo")
        case .stageImage: self = .insert("image-removals", key: "demo")
        case .finishImage: self = .delete("image-removals", key: "demo")
        }
    }

    var statement: String {
        switch self {
        case .insert: "INSERT"
        case .delete: "DELETE"
        }
    }

    var condition: String {
        switch self {
        case .insert(let namespace, let key, let filter):
            return "NEW.namespace = '\(namespace)'"
                + (key.map { " AND NEW.key = '\($0)'" } ?? "")
                + (filter.map { " AND (\($0))" } ?? "")
        case .delete(let namespace, let key):
            return "OLD.namespace = '\(namespace)'" + (key.map { " AND OLD.key = '\($0)'" } ?? "")
        }
    }
}


struct WriteInterruption {
    private let home: URL
    private let marker = "injected metadata fault \(UUID())"
    private let trigger = "interrupt_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")

    init(projectOperationIn home: URL, removing: Bool) throws {
        let write: RecordWrite =
            removing ? .delete("operations", key: "demo") : .insert("operations", key: "demo")
        try self.init(in: home, timing: .before, write: write)
    }

    init(restartHistoryIn home: URL, service: String) throws {
        try self.init(in: home, timing: .before, write: .insert("containers/demo", key: service))
    }

    init(subnetReceiptIn home: URL) throws {
        try self.init(in: home, timing: .after, write: .delete("retiring-subnets", key: "demo"))
    }

    init(exitHandoffIn home: URL, replay: Bool) throws {
        let write: RecordWrite = replay ? .delete("pending-exits") : .insert("pending-exits")
        try self.init(in: home, timing: .after, write: write)
    }

    init(exitIn home: URL, service: String, timing: RecoveryScenario.Timing) throws {
        try self.init(
            in: home,
            timing: timing,
            write: .insert(
                "containers/demo",
                key: service,
                matching:
                    "json_type(CAST(NEW.value AS TEXT), '$.history.lastExit') IS NOT NULL AND json_type(CAST(NEW.value AS TEXT), '$.history.dispatched') IS NULL"
            )
        )
    }

    init(in home: URL, retryAttempt timing: RecoveryScenario.Timing) throws {
        try self.init(
            in: home,
            timing: timing,
            write: .insert(
                "containers/demo",
                key: "worker",
                matching: "json_type(CAST(NEW.value AS TEXT), '$.history.dispatched') IS NOT NULL"
            )
        )
    }

    enum AllocationWrite: String, CaseIterable {
        case request, acceptance
    }

    init(in home: URL, allocation: AllocationWrite) throws {
        let filter: String
        switch allocation {
        case .request:
            filter = "json_type(CAST(NEW.value AS TEXT), '$.networkRelease.acquisition') IS NOT NULL"
        case .acceptance:
            filter = """
                json_type(CAST(NEW.value AS TEXT), '$.allocationAttempts') IS NULL
                AND EXISTS (
                    SELECT 1 FROM records WHERE namespace = 'containers/demo' AND key = 'app'
                    AND json_type(CAST(value AS TEXT), '$.allocationAttempts') IS NOT NULL
                )
                """
        }
        try self.init(
            in: home,
            timing: .before,
            write: .insert("containers/demo", key: "app", matching: filter)
        )
    }

    init(beforeOwnershipRelease home: URL) throws {
        try self.init(in: home, timing: .before, write: .delete("containers/demo", key: "app"))
    }

    init(beforeMoveReceipt home: URL) throws {
        try self.init(
            in: home,
            timing: .before,
            write: .insert(
                "retired-disks",
                matching: "json_type(CAST(NEW.value AS TEXT), '$.movePending') IS NULL"
            )
        )
    }

    init(logRollback home: URL) throws {
        try self.init(in: home, timing: .before, write: .delete("unpublished-logs"))
    }


    init(in home: URL, diskCleanup timing: RecoveryScenario.Timing) throws {
        try self.init(in: home, timing: timing, write: .delete("retired-disks"))
    }

    init(in home: URL, acknowledgement timing: RecoveryScenario.Timing) throws {
        try self.init(in: home, timing: timing, write: .insert("network-acknowledgements"))
    }

    init(in home: URL, cut: StorageScenario.Cut) throws {
        try self.init(in: home, timing: cut.timing, write: RecordWrite(cut.point))
    }

    fileprivate init(in home: URL, timing: RecoveryScenario.Timing, write: RecordWrite) throws {
        self.home = home
        let timing = timing == .before ? "BEFORE" : "AFTER"
        try execute(
            """
            CREATE TRIGGER \(trigger) \(timing) \(write.statement) ON records
            WHEN \(write.condition) BEGIN SELECT RAISE(ABORT, '\(marker)'); END
            """
        )
    }

    func remove() throws { try execute("DROP TRIGGER \(trigger)") }

    func observed(_ failure: String) -> Bool { failure.contains(marker) }

    private func execute(_ statement: String) throws {
        _ = try Database(home: home).read { try $0.keys("operations") }
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open(home.appendingPathComponent("metadata.db").path, &connection) == SQLITE_OK,
            sqlite3_busy_timeout(connection, 5_000) == SQLITE_OK,
            sqlite3_exec(connection, statement, nil, nil, nil) == SQLITE_OK
        else { throw Problem(String(cString: sqlite3_errmsg(connection))) }
    }
}


/// On a separate, persistent SQLite connection, data_version changes even
/// when two committed writes restore the original bytes.
final class MetadataObserver {
    private let database: OpaquePointer

    init(home: URL) throws {
        var handle: OpaquePointer?
        let path = home.appendingPathComponent("metadata.db").path
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Problem("Cannot observe metadata")
        }
        database = handle
    }

    deinit { sqlite3_close(database) }

    func version() throws -> Int64 {
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(database, "PRAGMA data_version", -1, &query, nil) == SQLITE_OK,
            sqlite3_step(query) == SQLITE_ROW
        else { throw Problem("Cannot read metadata version") }
        return sqlite3_column_int64(query, 0)
    }
}
