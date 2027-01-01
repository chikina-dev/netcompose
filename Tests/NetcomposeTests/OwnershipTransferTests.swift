import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {

    @Test func committedRemovalReleasesNameBeforeMove() async throws {
        let trial = try Evidence.Trial(["boundary/executed/ownership/reuse before move"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let up = request(.project(.up, ["app": offline, "peer": offline], []))
        try #require(await daemon.handle(up).code == 0)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let old = try #require(try files.load())
        let path = try files.directory
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path) }

        let result = await daemon.handle(request(.project(.down, nil, ["app"])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try files.membership()?["app"] == .vacant)
        try #require(try files.load() == nil)
        let journal = RetirementJournal(home: home)
        let receipt = try #require(try journal.pending().first)
        try #require(receipt.id == old.id)
        try #require(try StorageIdentity(in: path) == receipt.storage)

        let again = await daemon.handle(up)
        try #require(again.code == 0, "\(again.stderr)")
        let replacement = try #require(try files.load())
        try #require(replacement.id != old.id)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        try journal.purge(receipt, automatic: false)
        try #require(!manager.fileExists(atPath: path.path))
        try #require(try files.load() == replacement)
        try #require(try journal.pending().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func ownershipConstraintsRejectDanglingAndCrossProjectBindings() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/ownership/foreign keys"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let controller = try Controller(files: files, runtime: FakeRuntime())
        try await controller.apply(.up, spec: offline)
        let id = try #require(try files.load()?.id)
        try await controller.shutdown()
        try files.db.update { rows in
            let other = ProjectMetadata()
            try rows.insertProject(other, named: "other")
            let foreign = ContainerID()
            try rows.registerContainer(foreign, project: other.id, service: "app")
            try #require(throws: Problem.self) {
                try rows.change(
                    "UPDATE service_bindings SET container_id=? WHERE container_id=?",
                    [foreign.description, id.description]
                )
            }
            try #require(throws: Problem.self) {
                try rows.change("UPDATE service_bindings SET reservation=?", [TransactionID().description])
            }
            try #require(throws: Problem.self) {
                try rows.change("DELETE FROM containers WHERE id=?", [id.description])
            }
        }
        try #require(try files.membership()?["app"] == .assigned(id))
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: ["receipt", "binding", "participant", "disk", "decision"])
    func failedTransferRollsBackEveryOwner(_ point: String) async throws {
        let trial = try Evidence.Trial(["boundary/executed/ownership/rollback/\(point)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try ContainerFiles(home: home, project: "demo", service: "one")
        let other = try ContainerFiles(home: home, project: "demo", service: "two")
        let runtime = FakeRuntime()
        let workspace = Workspace(project: "demo", home: home, runtime: runtime, launches: LaunchScope())
        _ = try await workspace.run(.up, specs: ["one": offline, "two": offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let one = try #require(try first.load())
        let two = try #require(try other.load())
        let deleting = ["one": one.id, "two": two.id]
        let change = try first.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: deleting,
            declaration: nil
        )
        var stopped = [StoppedTarget]()
        for controller in await workspace.targets([]) {
            stopped.append(try await controller.stoppedTarget(for: change.id))
        }
        let effect: String
        switch point {
        case "receipt": effect = "INSERT ON retirements"
        case "binding": effect = "DELETE ON service_bindings"
        case "participant": effect = "UPDATE ON operation_participants"
        case "disk": effect = "DELETE ON disks"
        case "decision": effect = "UPDATE ON operations"
        default: throw Problem("Unknown cut")
        }
        // Fail at the second participant so the first owner's transfer must also unwind.
        let condition = point == "decision" ? "" : "WHEN (SELECT count(*) FROM retirements)=2"
        try first.db.update { rows in
            try rows.execute(
                "CREATE TRIGGER failTransfer AFTER \(effect) \(condition) BEGIN SELECT RAISE(ABORT,'transfer-cut'); END"
            )
        }
        let failure = try #require(throws: Problem.self) {
            try first.decide(change.id, stopped: stopped, activating: [], leases: [:], declaration: nil)
        }
        try #require(failure.description.contains("transfer-cut"))
        try first.db.update { try $0.execute("DROP TRIGGER failTransfer") }
        try #require(try first.load() == one)
        try #require(try other.load() == two)
        try #require(try RetirementJournal(home: home).pending().isEmpty)
        try #require(try first.pendingOperation()?.committed == false)
        try first.decide(change.id, stopped: stopped, activating: [], leases: [:], declaration: nil)
        let entries = try RetirementJournal(home: home).pending()
        try #require(Set(entries.map(\.id)) == Set(deleting.values))
        try #require(try first.membership()?.services.isEmpty == true)
        try #require(try first.pendingOperation()?.committed == true)
        try trial.finish(.passed)
    }
}
