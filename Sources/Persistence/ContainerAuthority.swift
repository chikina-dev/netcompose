import Domain
import Foundation
import Lifecycle

struct HostReservation: Codable, Equatable {
    let id: UUID
    let revision: UInt64
    let time: Date

    init(revision: UInt64, time: Date) {
        id = UUID()
        self.revision = revision
        self.time = time
    }
}

/// The container row fixes the command and its allocation window. A missing
/// field in a payload cannot turn an already charged attempt into a first send.
private struct Authority {
    let intent: Intent
    let fields: [String]

    init(_ intent: Intent) throws {
        self.intent = intent
        let count = intent.allocationAttempts?.started ?? 0
        let due = intent.allocationAttempts?.retryAt
        guard (0...3).contains(count), (count == 1 || count == 2) == (due != nil),
            intent.allocationAttempts == nil || count > 0,
            intent.allocationPrerequisite == nil || count < 3,
            (intent.commandRevision == 0) == (intent.head == nil)
        else { throw Problem("Incomplete command or retry window: \(intent.id)") }

        fields = [
            String(intent.commandRevision), intent.head?.operation.description ?? "",
            String(intent.allocationRevision), String(count),
            try Self.timestamp(due), try Self.timestamp(intent.allocationPrerequisite),
            String(intent.networkRelease?.attempts ?? -1),
            try Self.timestamp(intent.networkRelease?.retryAt),
        ]
    }

    private static func timestamp(_ value: Date?) throws -> String {
        guard let value else { return "" }
        let time = value.timeIntervalSinceReferenceDate
        guard time.isFinite else { throw Problem("Invalid retry clock") }
        return String(time)
    }
}


extension Records {
    static let hostHistory = """
        CREATE TABLE host_attempts(
            container_id TEXT NOT NULL REFERENCES containers(id) ON DELETE CASCADE,
            ordinal INTEGER NOT NULL CHECK(ordinal BETWEEN 1 AND 3),
            revision INTEGER NOT NULL CHECK(revision >= 0),
            attempt TEXT NOT NULL UNIQUE, reserved REAL NOT NULL,
            PRIMARY KEY(container_id, ordinal)
        );
        """

    static let authorityColumns = """
        command_revision INTEGER NOT NULL DEFAULT 0 CHECK(command_revision>=0),
        command_id TEXT,
        allocation_revision INTEGER NOT NULL DEFAULT 0 CHECK(allocation_revision BETWEEN 0 AND command_revision),
        host_count INTEGER NOT NULL DEFAULT 0 CHECK(host_count BETWEEN 0 AND 3),
        host_due REAL, prerequisite_due REAL,
        return_count INTEGER NOT NULL DEFAULT -1 CHECK(return_count BETWEEN -1 AND 3),
        return_due REAL,
        CHECK((command_revision=0)=(command_id IS NULL)),
        CHECK((host_count IN (1,2))=(host_due IS NOT NULL)),
        CHECK(host_count<3 OR prerequisite_due IS NULL),
        CHECK(return_count NOT IN (1,2) OR return_due IS NOT NULL),
        CHECK(return_count NOT IN (-1,3) OR return_due IS NULL)
        """

    func settleHostAttempts(_ intent: Intent) throws {
        guard intent.allocationAttempts == nil, intent.hostReservations == nil else {
            throw Problem("Host attempts are still active")
        }
        try change("DELETE FROM host_attempts WHERE container_id=?", [intent.id.description])
    }

    func storeAuthority(_ intent: Intent) throws {
        let authority = try Authority(intent)
        try updateHostHistory(intent)
        guard
            try change(
                """
                UPDATE containers SET command_revision=?,command_id=nullif(?,''),
                    allocation_revision=?,host_count=?,host_due=nullif(?,''),prerequisite_due=nullif(?,''),
                    return_count=?,return_due=nullif(?,'')
                WHERE id=? AND command_revision<=?
                """,
                authority.fields + [intent.id.description, String(intent.commandRevision)]
            ) == 1
        else { throw Problem("Missing or superseded command owner: \(intent.id)") }
    }

    /// Only the next ordinal may be appended. The journal belongs to the
    /// outstanding allocation and is retired with that responsibility.
    private func updateHostHistory(_ intent: Intent) throws {
        let id = intent.id.description
        guard let stamps = intent.hostReservations, let last = stamps.last else {
            if intent.allocationAttempts == nil,
                try !select("SELECT 1 FROM host_attempts WHERE container_id=? LIMIT 1", [id]).isEmpty
            {
                throw Problem("Outstanding host attempts require a settlement")
            }
            return
        }
        let previous = String(stamps.count - 1)
        let time = String(last.time.timeIntervalSinceReferenceDate)
        try change(
            """
            INSERT INTO host_attempts(container_id,ordinal,revision,attempt,reserved)
            SELECT id,host_count+1,allocation_revision,?,? FROM containers
            WHERE id=? AND allocation_revision=? AND host_count=? AND host_count<3
              AND (host_due IS NULL OR host_due<=?) AND (prerequisite_due IS NULL OR prerequisite_due<=?)
            """,
            [last.id.uuidString, time, id, String(last.revision), previous, time, time]
        )
        try checkHostHistory(intent)
    }

    private func checkHostHistory(_ intent: Intent) throws {
        let entries = intent.hostReservations ?? []
        guard entries.count == (intent.allocationAttempts?.started ?? 0) else {
            throw Problem("Incomplete allocation history: \(intent.id)")
        }
        guard !entries.isEmpty else { return }
        let predicates = Array(repeating: "(?,?,?,?)", count: entries.count).joined(separator: ",")
        let expected = entries.enumerated().flatMap { index, stamp in
            [
                String(index + 1), String(stamp.revision), stamp.id.uuidString,
                String(stamp.time.timeIntervalSinceReferenceDate),
            ]
        }
        let count = try select(
            """
            WITH expected(ordinal,revision,attempt,reserved) AS (VALUES \(predicates))
            SELECT count(*) FROM host_attempts h JOIN expected e
              ON h.ordinal=e.ordinal AND h.revision=e.revision
              AND h.attempt=e.attempt AND h.reserved=e.reserved
            WHERE h.container_id=?
            """,
            expected + [intent.id.description]
        )
        guard count == [[String(entries.count)]] else {
            throw Problem("Changed host reservation: \(intent.id)")
        }
        if let last = entries.last, let due = intent.allocationAttempts?.retryAt {
            let minimum = last.time.addingTimeInterval(entries.count == 1 ? 90 : 180)
            guard due == minimum else { throw Problem("Premature allocation deadline") }
        }
    }

    func validateAuthority(_ intent: Intent) throws {
        try checkHostHistory(intent)
        let authority = try Authority(intent)
        guard
            try select(
                """
                SELECT id FROM containers WHERE command_revision=? AND command_id IS nullif(?,'')
                    AND allocation_revision=? AND host_count=? AND host_due IS nullif(?,'')
                    AND prerequisite_due IS nullif(?,'') AND return_count=? AND return_due IS nullif(?,'')
                    AND id=? AND host_count=(SELECT count(*) FROM host_attempts WHERE container_id=containers.id)
                    AND NOT EXISTS (SELECT 1 FROM disks WHERE container_id=containers.id AND manual_stop IS NOT ?)
                """,
                authority.fields + [intent.id.description, intent.manuallyStopped ? "1" : "0"]
            ) == [[intent.id.description]]
        else { throw Problem("Command or allocation history changed: \(intent.id)") }
    }

    func requireHostSlot(_ id: ContainerID, revision: UInt64, now: Date) throws {
        guard
            try select(
                """
                SELECT id FROM containers WHERE id=? AND allocation_revision=? AND host_count<3
                    AND (host_due IS NULL OR host_due<=?) AND (prerequisite_due IS NULL OR prerequisite_due<=?)
                """,
                [id.description, String(revision)]
                    + Array(repeating: String(now.timeIntervalSinceReferenceDate), count: 2)
            ) == [[id.description]]
        else { throw Problem("Allocation retry not due or exhausted: \(id)") }
    }
}
