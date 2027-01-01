import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import SQLite3
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// Only installed in the exit-test process. In DELETE mode the journal
/// unlink is SQLite's commit point. Forward the real filesystem operation
/// before cutting power, including writes buried inside an owner.
private enum MetadataCut {
    private struct Probe {
        let marker: URL
        let cut: Int
        let reservation: String?
        var count = 0

        /// While the writer still holds SQLite's exclusive lock, examine a
        /// private copy. No query or callback is installed on the writer.
        func reached() throws -> Bool {
            guard let reservation else { return count == cut }
            let home = marker.deletingLastPathComponent()
            let copies = home.appendingPathComponent("probe")
            let copy = copies.appendingPathComponent("metadata.db")
            let files = FileManager.default
            try files.createDirectory(at: copies, withIntermediateDirectories: true)
            try files.copyItem(at: home.appendingPathComponent("metadata.db"), to: copy)
            defer { try? files.removeItem(at: copy) }
            let rows = try Records(home: copies, create: false)
            return try rows.select(
                "SELECT service FROM launch_deliveries WHERE state='reserved' AND service=?",
                [reservation]
            ) == [[reservation]]
        }
    }

    private static let probe = Mutex<Probe?>(nil)

    static func install(home: URL, cut: Int, reservation: String?) throws {
        let mode = try Database(home: home).read { try $0.select("PRAGMA journal_mode") }
        guard mode == [["delete"]], let unix = sqlite3_vfs_find(nil),
            String(cString: unix.pointee.zName) == "unix", let name = strdup("observe-commit")
        else { throw Problem("Missing SQLite rollback-journal boundary") }

        // VFS and name must remain valid for the lifetime of this child.
        let vfs = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        vfs.initialize(to: unix.pointee)
        vfs.pointee.zName = UnsafePointer(name)
        vfs.pointee.xDelete = { _, path, sync in
            guard let unix = sqlite3_vfs_find("unix"), let remove = unix.pointee.xDelete else {
                return SQLITE_IOERR
            }
            let result = remove(unix, path, sync)
            if result == SQLITE_OK, let path, String(cString: path).hasSuffix("/metadata.db-journal") {
                MetadataCut.record()
            }
            return result
        }
        probe.withLock {
            $0 = Probe(marker: home.appendingPathComponent("cut"), cut: cut, reservation: reservation)
        }
        guard sqlite3_vfs_register(vfs, 1) == SQLITE_OK else { throw Problem("Cannot trace metadata") }
    }

    private static func record() {
        probe.withLock { current in
            current?.count += 1
            do {
                guard let current, try current.reached() else { return }
                try terminateWriter(at: current.reservation ?? String(current.count), witness: current.marker)
            } catch { _exit(2) }
        }
    }

    static func finish() throws -> Never {
        guard let current = probe.withLock({ $0 }) else { throw Problem("No SQLite probe") }
        try terminateWriter(at: "complete-\(current.count)", witness: current.marker)
    }
}


extension RecoveryContractTests {
    @Test(.serialized, arguments: [false, true])
    func replayEveryMetadataCommit(survives: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/everyCommit/liveNetwork=\(survives)"])
        // Discover the end by running one complete operation. A new nested
        // write automatically creates another mandatory exit test.
        try await replayMetadataCuts(survives: survives, request: false)
        try trial.finish(.passed)
    }

    @Test(.serialized, arguments: [false, true])
    func replayDependentRequestAtEveryMetadataCommit(survives: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/dependentRequest/liveNetwork=\(survives)"
        ])
        try await replayMetadataCuts(survives: survives, request: true)
        try trial.finish(.passed)
    }

    private func replayMetadataCuts(survives: Bool, request: Bool) async throws {
        var cut = 1
        var reached = Set<String>()
        while try await RecoveryContractTests().recoverMetadataCommit(
            cut,
            survives: survives,
            request: request,
            reached: &reached
        ) {
            cut += 1
        }
        try #require(cut > 18)
        // The writer count alone cannot distinguish two orders that
        // happened to cut the same participant twice.
        let required: Set<String> = ["open", "committed", "published", "app/started", "db/started"]
        try #require(required.isSubset(of: reached), "Unobserved commits: \(required.subtracting(reached))")
        // Ordinals are not identities. Exercise both reservations by
        // name as well, regardless of which ordering the ordinal pass saw.
        for name in ["app", "db"] {
            let rule = "boundary/executed/convergence/reservation/\(name)/\(request)/\(survives)"
            let trial = try Evidence.Trial([rule])
            _ = try await RecoveryContractTests().recoverMetadataCommit(
                cut,
                survives: survives,
                request: request,
                reservation: name,
                reached: &reached
            )
            try trial.finish(.passed)
        }
        try #require(reached.isSuperset(of: ["app/reserved", "db/reserved"]))
    }

    private func recoverMetadataCommit(
        _ cut: Int,
        survives: Bool,
        request: Bool,
        reservation: String? = nil,
        reached: inout Set<String>
    ) async throws -> Bool {
        let peer = SurvivingNetwork()
        let endpoint = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
        let listener = try peer.serve(at: endpoint)
        defer {
            listener.close()
            try? FileManager.default.removeItem(at: endpoint)
            try? FileManager.default.removeItem(at: home)
        }
        let location = home
        let spec = connected
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [
                location = location as URL, spec = spec as Spec, cut = cut as Int, endpoint = endpoint as URL,
                request = request as Bool, reservation = reservation as String?
            ] in
            let runtime = FakeRuntime(networkService: SurvivingNetwork.connection(to: endpoint))
            if request {
                let fixture = RecoveryContractTests()
                let catalog = try await fixture.makeCatalog(in: location)
                let daemon = Daemon(home: location, runtime: runtime, catalog: catalog)
                try await daemon.restore()
                let app = Spec(
                    image: spec.image,
                    command: spec.command,
                    networks: spec.networks,
                    dependsOn: ["db"]
                )
                let project = ProjectSpec(name: "demo", services: ["db": spec, "app": app])
                let command = fixture.request(.up(project, selected: ["app"], build: false))
                let receipts = AsyncStream<UUID>.makeStream()
                try MetadataCut.install(home: location, cut: cut, reservation: reservation)
                let response = Task {
                    defer { receipts.continuation.finish() }
                    return await daemon.handle(command, registrations: receipts.continuation)
                }
                var iterator = receipts.stream.makeAsyncIterator()
                guard let id = await iterator.next() else { throw Problem("Missing admission receipt") }
                try id.uuidString.write(
                    to: location.appendingPathComponent("accepted"),
                    atomically: true,
                    encoding: .utf8
                )
                let output = await response.value
                guard output.code == 0, output.operationID == id, await iterator.next() == nil,
                    await runtime.launchOwners.map(\.service) == ["db", "app"]
                else { throw Problem("Unexpected launch result: \(output.stderr)") }
                try MetadataCut.finish()
            }
            let workspace = Workspace(
                project: "demo",
                home: location,
                runtime: runtime,
                launches: LaunchScope()
            )
            try MetadataCut.install(home: location, cut: cut, reservation: reservation)
            _ = try await workspace.run(.up, specs: ["app": spec, "db": spec], selected: [])
            try MetadataCut.finish()
        }

        let marker = try String(contentsOf: location.appendingPathComponent("cut"), encoding: .utf8)
        let complete = reservation == nil && marker == "complete-\(cut - 1)"
        try #require(complete || marker == (reservation ?? String(cut)))
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let operation = try file.pendingOperation()
        let reserved = try file.db.read {
            try $0.select(
                """
                SELECT attempt,container_id FROM launch_deliveries
                WHERE state='reserved' AND absence_epoch IS NULL ORDER BY attempt
                """
            )
        }
        let metadata = try file.db.read { try $0.get(file.projectKey) }
        let committed = metadata?.lastCommit != nil
        // The commit preserves membership. Exposure is a later transaction
        // which retires the candidate after recording the whole group.
        let published = committed && operation == nil
        if !complete {
            if operation != nil { reached.insert(committed ? "committed" : "open") }
            if published { reached.insert("published") }
            let rows = try file.db.read { try $0.select("SELECT service,state FROM launch_deliveries") }
            if let reservation { try #require(rows.contains([reservation, "reserved"])) }
            for row in rows { reached.insert(row.joined(separator: "/")) }
        }
        if let operation { try #require(operation.committed == committed) }
        if complete { try #require(committed && operation == nil) }
        let transaction = operation?.change.id ?? metadata?.lastCommit
        let receipt: UUID?
        if request {
            receipt = try admissionAtCut(file, transaction: transaction, complete: complete)
            if let operation {
                try #require(operation.intent?.operation == receipt)
                let member = try #require(operation.intent?.members["app"])
                try #require(member.imageSource?.dependsOn == ["db"])
                if let boot = member.boot {
                    try #require(boot.spec == member.imageSource)
                } else {
                    try #require(!committed && operation.launchAttempts == nil)
                }
            }
        } else {
            receipt = nil
        }

        let before = try await peer.beginRecovery()
        let runtime = FakeRuntime(networkService: survives ? peer : nil)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        if survives, let operation {
            try await peer.awaitReservedCommit(operation.change.id, on: daemon, clock: clock)
        }
        try #require(await runtime.launchRequests == 0)
        try #require(try file.pendingOperations().isEmpty)
        let absent = try file.db.read {
            try $0.select(
                """
                SELECT attempt,container_id FROM launch_deliveries
                WHERE state='reserved' AND absence_epoch IS NOT NULL ORDER BY attempt
                """
            )
        }
        try #require(absent == reserved)
        let owners = try LocalStorage(home: home).durableOwners()
        try #require(owners.issues.isEmpty)
        for row in reserved {
            try #require(!owners.containers.values.joined().contains { $0.description == row[1] })
        }
        if let receipt {
            let store = LocalStorage(home: home)
            let result = try #require(try store.result(receipt))
            let expected: OperationResult.Outcome = published ? .achieved : .failed
            try #require(result.outcomes == ["app": expected, "db": expected])
            try #require(result.code == (published ? 0 : 1))
            if committed && !published { try #require(result.stderr.contains("No publication evidence")) }
            let observed = await daemon.observeResult(receipt)
            try #require(observed.operationID == receipt && observed.code == result.code)
            try #require(try store.unfinishedRequests().isEmpty)
        }
        if survives, let id = operation?.change.id ?? metadata?.lastCommit {
            try await peer.verifyRecovery(of: id, from: before, committed: committed)
        }
        for service in ["app", "db"] {
            let files = try ContainerFiles(home: home, project: "demo", service: service)
            let record = try files.inspect().record
            if committed {
                let id = try #require(metadata?.inventory?.containers[service])
                try #require(record?.id == id)
                try #require(try await daemon.workspace("demo").existing(service).state == .stopped)
            } else {
                try #require(record == nil)
            }
        }
        try await daemon.shutdown()
        return !complete
    }

    /// The durable ID is visible even if the process died between commit
    /// and delivery of its first response to the waiting client.
    private func admissionAtCut(
        _ files: ContainerFiles,
        transaction: TransactionID?,
        complete: Bool
    ) throws -> UUID? {
        let marker = home.appendingPathComponent("accepted")
        let delivered = FileManager.default.fileExists(atPath: marker.path)
        return try files.db.read { rows in
            let requests = try rows.select("SELECT id,terminal FROM requests")
            guard let transaction else {
                try #require(requests.isEmpty && !delivered && !complete)
                return nil
            }
            try #require(requests.count == 1)
            let id = try #require(UUID(uuidString: requests[0][0]))
            if complete { try #require(delivered && requests[0][1] == "1") }
            if delivered {
                try #require(try String(contentsOf: marker, encoding: .utf8) == id.uuidString)
            }
            let members = try rows.select(
                """
                SELECT service,disk FROM request_members
                WHERE request=? AND candidate=? AND original IS NULL AND demand='create' ORDER BY service
                """,
                [id.uuidString, transaction.description]
            )
            try #require(members.map { $0[0] } == ["app", "db"])
            let dependencies = try rows.select(
                """
                SELECT d.service,dep.service,dep.dependency_id FROM launch_deliveries d
                LEFT JOIN launch_dependencies dep ON dep.container_id=d.container_id AND dep.origin='vm'
                    AND dep.source=d.attempt WHERE d.candidate=? AND d.service='app'
                """,
                [transaction.description]
            )
            if complete || !dependencies.isEmpty {
                try #require(dependencies == [["app", "db", members[1][1]]])
            }
            return id
        }
    }
}
