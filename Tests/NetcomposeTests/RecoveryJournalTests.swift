import Domain
import Foundation
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {

    @Test func directoryImportPinsDependenciesWithoutInventingAVM() async throws {
        let trial = try Evidence.Trial(["boundary/executed/persistence/directoryDependencies"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        for name in ["app", "db"] {
            let source = files.parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let spec = Spec(
                image: image,
                command: ["run"],
                restart: .always,
                dependsOn: name == "app" ? ["db"] : []
            )
            let boot = BootConfig(spec: spec, digest: "test", arguments: spec.command)
            let legacy: [String: Any] = [
                "version": 1, "project": "demo", "service": name, "manuallyStopped": false,
                "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
            ]
            try JSONSerialization.data(withJSONObject: legacy).write(
                to: source.appendingPathComponent("config.json")
            )
            try Data("clean".utf8).write(to: source.appendingPathComponent("rootfs.ext4"))
        }
        try Migration(home: home, project: "demo").run()
        let record = try #require(try files.load())
        let db = try #require(try files.restorationMembership(for: record)["db"].id)
        try files.db.read { rows in
            try #require(try rows.get(files.index)?.launchGeneration == nil)
            try #require(try rows.select("SELECT attempt FROM launch_deliveries").isEmpty)
            try #require(
                try rows.select("SELECT container_id,service,dependency_id FROM launch_dependencies")
                    == [[record.id.description, "db", db.description]]
            )
        }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        try #require(await runtime.launchOwners.map(\.service).sorted() == ["app", "db"])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func damagedNoticeDoesNotBlockAnotherTransactionsReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/persistence/noticeIsolation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let change = NetworkChange(project: "demo", requests: [:], subnets: ["10.1.0.0/24"])
        var request = try files.begin(change, deleting: [:], declaration: nil)
        _ = try await NetworkCoordinator.prepare(&request, networks: runtime.networks, storage: files)
        try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        try await runtime.networks.perform(.commit(request.id))
        try files.simulateCompletion(request.id)
        let notice = try #require(try files.pendingAcknowledgements().first)
        let key = ReconciliationTarget.networkNotice(notice)
        let invalid = Key<PendingAcknowledgement>("network-acknowledgements", "broken")
        let mismatch = Key<PendingAcknowledgement>("network-acknowledgements", "foreign")
        try files.db.update { rows in
            try rows.write(invalid, Data([1]))
            try rows.put(mismatch, notice)
        }
        let inventory = try files.acknowledgementInventory()
        try #require(Set(inventory.issues.keys) == ["broken", "foreign"])
        try #require(inventory.pending == [notice])
        try #require(await daemon.discoverWork(.durable).contains(key))
        let before = try await daemon.health()
        try #require(before.stdout.contains(request.id.description))
        _ = await daemon.review(key)
        try #require(try await runtime.networks.perform(.inspect).receipts[request.id] == nil)
        try #require(try !files.hasPendingAcknowledgement(notice))
        try #require(await !daemon.discoverWork(.durable).contains(key))
        let after = try await daemon.health()
        try #require(!after.stdout.contains(request.id.description))
        try #require(after.stdout.contains("broken") && after.stdout.contains("foreign"))
        try files.db.read { rows in
            try #require(try rows.data(invalid) == Data([1]))
            try #require(try rows.get(mismatch) == notice)
        }
        try await daemon.shutdown()
        let migrated = try files.acknowledgementInventory()
        try #require(Set(migrated.issues.keys) == ["broken", "foreign"])
        try #require(migrated.pending.isEmpty)
        try trial.finish(.passed)
    }
}
