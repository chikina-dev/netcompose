import CryptoKit
import Domain
import Foundation
import SQLite3
import Synchronization

/// SQLite admits one writer at a time, but its busy handler does not order
/// competing connections. A new writer can overtake every retry of a waiter.
/// Use one FIFO per home, only for the synchronous lifetime of a write.
private enum MetadataWriters {
    private struct Entry {
        let queue = DispatchQueue(label: "netcompose.metadata.writer")
        var users = 0
    }

    private struct Registry {
        let current = DispatchSpecificKey<String>()
        var entries = [String: Entry]()

        mutating func acquire(_ key: String) throws -> DispatchQueue {
            guard DispatchQueue.getSpecific(key: current) != key else {
                throw Problem("Nested metadata write")
            }
            var entry = entries[key] ?? Entry()
            if entry.users == 0 { entry.queue.setSpecific(key: current, value: key) }
            entry.users += 1
            entries[key] = entry
            return entry.queue
        }

        mutating func release(_ key: String) {
            entries[key]?.users -= 1
            if entries[key]?.users == 0 { entries[key] = nil }
        }
    }

    private static let registry = Mutex(Registry())

    static func write<T>(in home: URL, _ body: () throws -> T) throws -> T {
        let key = home.resolvingSymlinksInPath().standardizedFileURL.path
        let writer = try registry.withLock { try $0.acquire(key) }
        defer { registry.withLock { $0.release(key) } }
        return try writer.sync(execute: body)
    }
}


/// Connections never escape a synchronous operation. In particular, a VM
/// launch or an IPC round trip cannot extend a SQLite write transaction.
struct Database: Sendable {
    let home: URL

    private func openWriter() throws -> Records {
        let records = try Records(home: home)
        try records.installOwnershipSchema()
        return records
    }

    func read<T>(_ body: (Records) throws -> T) throws -> T {
        let connection = try Records(home: home)
        let records: Records
        if connection.hasCurrentLayout {
            records = connection
        } else {
            // Schema creation takes a write transaction.
            records = try MetadataWriters.write(in: home) { try openWriter() }
        }
        try records.execute("BEGIN DEFERRED")
        defer { try? records.execute("ROLLBACK") }
        return try body(records)
    }

    /// Only a COMMIT failure can have an ambiguous outcome. The witness is
    /// produced after all writes, then checked on a fresh connection without
    /// creating a missing database or re-running the mutation.
    func commit<Witness>(
        _ write: (Records) throws -> Witness,
        verify: (Records, Witness) throws -> CommitObservation
    ) throws -> Witness {
        try MetadataWriters.write(in: home) {
            try commitWithWitness(write, verify: verify)
        }
    }

    private func commitWithWitness<Witness>(
        _ write: (Records) throws -> Witness,
        verify: (Records, Witness) throws -> CommitObservation
    ) throws -> Witness {
        var prepared: Witness?
        do {
            return try transaction { rows in
                let witness = try write(rows)
                prepared = witness
                return witness
            }
        } catch {
            guard let witness = prepared else { throw error }
            let observation: CommitObservation
            do {
                let rows = try Records(home: home, create: false)
                try rows.execute("BEGIN DEFERRED")
                defer { try? rows.execute("ROLLBACK") }
                observation = try verify(rows, witness)
            } catch {
                throw UnconfirmedWrite(reason: String(describing: error))
            }

            switch observation {
            case .applied: return witness
            case .notApplied: throw error
            case .unknown: throw UnconfirmedWrite(reason: String(describing: error))
            }
        }
    }


    func update<T>(_ body: (Records) throws -> T) throws -> T {
        try MetadataWriters.write(in: home) { try transaction(body) }
    }

    private func transaction<T>(_ body: (Records) throws -> T) throws -> T {
        let records = try openWriter()
        try records.execute("BEGIN IMMEDIATE")
        do {
            let result = try body(records)
            try records.execute("COMMIT")
            return result
        } catch {
            try? records.execute("ROLLBACK")
            throw error
        }
    }
}


enum CommitObservation {
    case applied, notApplied, unknown

    static func compare<Value: Equatable>(_ actual: Value, prior: Value, next: Value) -> Self {
        if actual == next { return .applied }
        if actual == prior { return .notApplied }
        return .unknown
    }
}

struct UnconfirmedWrite: Error, CustomStringConvertible {
    let reason: String
    var description: String { "Metadata commit unconfirmed: \(reason)" }
}


/// Corrupt payloads belong to one key. A failed query still invalidates the
/// whole observation and must propagate to the caller.
enum Inspection<Value> {
    case absent
    case available(Value)
    case damaged(Problem)
}


struct Key<Value: Codable> {
    let namespace: String
    let name: String

    init(_ namespace: String, _ name: String) {
        self.namespace = namespace
        self.name = name
    }
}


/// The payload can go missing or be replaced with a valid older value.
/// Store the exact bytes' identity separately in the same transaction.
/// Neither row can independently authorize an effect.
private enum Witness {
    static let namespaces: Set<String> = [
        "stops", "stopped-allocations", "retiring-subnets", "unpublished-logs",
        "operation-requests", "operation-results", "request-declarations", "operation-completions",
        "aborts", "abort-targets", "remote-aborts", "abort-requests",
    ]

    static func key<T>(_ key: Key<T>) -> Key<Data> {
        Key("witness/" + key.namespace, key.name)
    }

    static func digest<T>(_ key: Key<T>, _ bytes: Data) -> Data {
        var hash = SHA256()
        hash.update(data: Data((key.namespace + "\0" + key.name + "\0").utf8))
        hash.update(data: bytes)
        return Data(hash.finalize())
    }
}


final class Records {
    private let db: OpaquePointer

    init(home: URL, create: Bool = true) throws {
        if create {
            try FileManager.default.createDirectory(
                at: home,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard let path = realpath(home.path, nil) else { throw Problem("Cannot resolve metadata directory") }
        defer { free(path) }
        let file = String(cString: path) + "/metadata.db"
        var info = stat()
        if lstat(file, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw Problem("Invalid metadata file")
            }
        }
        var handle: OpaquePointer?
        let flags =
            (create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY)
            | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(file, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw Problem("Cannot open metadata database: \(message)")
        }
        db = handle
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys = ON")
        guard try select("PRAGMA foreign_keys") == [["1"]] else {
            throw Problem("SQLite foreign keys unavailable")
        }
    }

    deinit { sqlite3_close(db) }

    private var failure: Problem { Problem("Metadata: " + String(cString: sqlite3_errmsg(db))) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private func query<T>(_ sql: String, _ args: [String], _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure
        }
        defer { sqlite3_finalize(statement) }
        for (index, arg) in args.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), arg, -1, transient) == SQLITE_OK else {
                throw failure
            }
        }
        return try body(statement)
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    /// Bound parameters only. Statement handles stay inside this connection.
    func select(_ sql: String, _ arguments: [String] = []) throws -> [[String]] {
        try query(sql, arguments) { statement in
            var result = [[String]]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    let row = try (0..<sqlite3_column_count(statement)).map { column in
                        guard let text = sqlite3_column_text(statement, column) else {
                            throw Problem("Missing ownership column")
                        }
                        return String(cString: text)
                    }
                    result.append(row)
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    @discardableResult
    func change(_ sql: String, _ arguments: [String]) throws -> Int {
        try query(sql, arguments) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            return Int(sqlite3_changes(db))
        }
    }


    func keys(_ namespace: String) throws -> [String] {
        let sql =
            Witness.namespaces.contains(namespace)
            ? "SELECT DISTINCT key FROM records WHERE namespace IN (?1,'witness/' || ?1) ORDER BY key"
            : "SELECT key FROM records WHERE namespace=? ORDER BY key"
        return try query(sql, [namespace]) { statement in
            var names = [String]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: names.append(String(cString: sqlite3_column_text(statement, 0)))
                case SQLITE_DONE: return names
                default: throw failure
                }
            }
        }
    }

    func inspect<T>(_ key: Key<T>) throws -> Inspection<T> {
        do {
            guard let value = try get(key) else { return .absent }
            return .available(value)
        } catch {
            return .damaged(Problem("Invalid record: \(key.namespace)/\(key.name)"))
        }
    }

    func get<T>(_ key: Key<T>) throws -> T? {
        guard let data = try checkedData(key) else { return nil }
        let value = try JSONDecoder().decode(T.self, from: data)
        if let intent = value as? Intent { try validateAuthority(intent) }
        return value
    }

    private func checkedData<T>(_ key: Key<T>) throws -> Data? {
        let bytes = try data(key)
        guard Witness.namespaces.contains(key.namespace) else { return bytes }
        let saved = try data(Witness.key(key))
        guard saved == bytes.map({ Witness.digest(key, $0) }) else {
            throw Problem("Record evidence changed: \(key.namespace)/\(key.name)")
        }
        return bytes
    }

    /// The domain owner must still authorize the transition. This protects
    /// the previous observation from being silently replaced during repair.
    func saveEvidence<T>(_ key: Key<T>, _ value: T?) throws {
        guard Witness.namespaces.contains(key.namespace) else { throw Problem("Unknown evidence owner") }
        _ = try checkedData(key)
        let bytes = try value.map { try encode($0) }
        try write(key, bytes)
        try write(Witness.key(key), bytes.map { Witness.digest(key, $0) })
    }

    func data<T>(_ key: Key<T>) throws -> Data? {
        try query("SELECT value FROM records WHERE namespace=? AND key=?", [key.namespace, key.name]) {
            statement in
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                if sqlite3_column_bytes(statement, 0) == 0 { return Data() }
                guard let bytes = sqlite3_column_blob(statement, 0) else {
                    throw Problem("Missing metadata value")
                }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            default: throw failure
            }
        }
    }

    /// Compare decoded values in the caller's write transaction. The caller owns
    /// the whole change, including any other rows that must commit with it.
    func replace<Value: Equatable>(
        _ key: Key<Value>,
        matching expected: Value?,
        with next: Value?
    ) throws {
        guard try get(key) == expected else {
            throw Problem("Metadata changed: \(key.namespace)/\(key.name)")
        }
        try put(key, next)
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    func put<T>(_ key: Key<T>, _ value: T?) throws {
        if let intent = value as? Intent { try storeAuthority(intent) }
        let data = try value.map { try encode($0) }
        try write(key, data)
    }

    func write<T>(_ key: Key<T>, _ data: Data?) throws {
        let sql =
            data == nil
            ? "DELETE FROM records WHERE namespace=? AND key=?"
            : Self.storePayload
        try query(sql, [key.namespace, key.name]) { statement in
            if let data {
                let status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), transient)
                }
                guard status == SQLITE_OK else { throw failure }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }
}
