import Domain
import Foundation
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct NetworkReservationTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let runtime = FakeRuntime()
    private let lan = NetworkConfig(name: "lan", subnet: "10.2.0.0/29")

    private func spec(_ ip: String? = nil, command: String = "run") -> Spec {
        Spec(
            image: "local/test",
            command: [command],
            restart: .unlessStopped,
            networks: [Attachment(lan, ip: ip)],
            environment: ["SECRET": "not-for-reservations"]
        )
    }

    private func reopen() async throws -> Workspace {
        let workspace = Workspace(project: "demo", home: home, runtime: runtime, launches: LaunchScope())
        let recovered = try StartupCleanup.run(in: home)
        let files = try recovered["demo"]?.get() ?? []
        let plan = try await workspace.planRestoration(files)
        _ = try await ResourceInventory.reconcile([plan], networks: runtime.networks, mode: .startup)
        return workspace
    }

    @Test func restoredOwnersCanUseOnlyTheirOwnFixedAddresses() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/fixedPool"])
        defer { try? FileManager.default.removeItem(at: home) }
        let services = ["dynamic": spec(), "fixed": spec("10.2.0.2"), "idle": spec("10.2.0.3")]
        let first = try await reopen()
        _ = try await first.run(.up, specs: services, selected: ["dynamic", "fixed"])
        try await first.shutdown()
        let next = try await reopen()
        try #require(try await next.existing("dynamic").interfaceSnapshot?.1.first?.ip == "10.2.0.4")
        try #require(try await next.existing("fixed").interfaceSnapshot?.1.first?.ip == "10.2.0.2")
        _ = try await next.run(.up, specs: services, selected: ["idle"])
        try #require(try await next.existing("idle").interfaceSnapshot?.1.first?.ip == "10.2.0.3")
        _ = try await next.run(.down, selected: [])
        try trial.finish(.passed)
    }


    @Test func partialUpKeepsUncreatedServiceAddressThroughRestart() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let services = ["dynamic": spec(), "fixed": spec("10.2.0.2")]
        let first = try await reopen()
        _ = try await first.run(.up, specs: services, selected: ["dynamic"])
        try await first.shutdown()

        let restored = try await reopen()
        #expect(try await restored.existing("dynamic").interfaceSnapshot?.1.first?.ip == "10.2.0.3")
        _ = try await restored.run(.up, specs: services, selected: ["fixed"])
        #expect(try await restored.existing("fixed").interfaceSnapshot?.1.first?.ip == "10.2.0.2")
        _ = try await restored.run(.down, selected: [])
    }


    @Test func onlyFullDownForgetsTheDeclaration() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        let services = ["dynamic": spec(), "fixed": spec("10.2.0.2")]
        _ = try await workspace.run(.up, specs: services, selected: ["dynamic"])
        _ = try await workspace.run(.down, selected: ["dynamic"])
        try await workspace.shutdown()

        let restored = try await reopen()
        _ = try await restored.single("other", action: .up, spec: spec())
        #expect(try await restored.existing("other").interfaceSnapshot?.1.first?.ip == "10.2.0.3")
        _ = try await restored.run(.down, selected: ["other"])
        await #expect(throws: Problem.self) {
            try await restored.single("conflict", action: .up, spec: spec("10.2.0.2"))
        }
        try await restored.shutdown()

        let empty = try await reopen()
        _ = try await empty.run(.down, selected: [])
        _ = try await empty.single("free", action: .up, spec: spec())
        #expect(try await empty.existing("free").interfaceSnapshot?.1.first?.ip == "10.2.0.2")
        _ = try await empty.run(.down, selected: [])
    }


    @Test func failedUpKeepsPreviousReservationAndSuccessfulNoOpUpdatesIt() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        _ = try await workspace.run(.up, specs: ["a": spec(), "b": spec("10.2.0.2")], selected: ["a"])
        let changed = ["a": spec(), "b": spec("10.2.0.4"), "c": spec(command: "fail-boot")]
        await #expect(throws: Problem.self) {
            try await workspace.run(.up, specs: changed, selected: ["c"])
        }
        try await workspace.shutdown()

        let restored = try await reopen()
        #expect(try await restored.existing("a").interfaceSnapshot?.1.first?.ip == "10.2.0.3")
        _ = try await restored.run(.up, specs: changed, selected: ["a"])
        _ = try await restored.single("new", action: .up, spec: spec())
        #expect(try await restored.existing("new").interfaceSnapshot?.1.first?.ip == "10.2.0.2")
        await #expect(throws: Problem.self) {
            try await restored.single("taken", action: .up, spec: spec("10.2.0.4"))
        }
        _ = try await restored.run(.down, selected: [])
    }

    @Test func writeFailureRollsBackOnlyTheNewVM() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        let services = ["a": spec(), "b": spec("10.2.0.2")]
        _ = try await workspace.run(.up, specs: services, selected: ["a"])
        let store = try NetworkReservationStore(home: home, project: "demo")
        let original = try #require(store.db.read { try $0.data(store.key) })
        #expect(!String(decoding: original, as: UTF8.self).contains("not-for-reservations"))

        let folder = home
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let next = ["a": spec(), "b": spec("10.2.0.5"), "c": spec()]
        await #expect(throws: (any Error).self) {
            try await workspace.run(.up, specs: next, selected: ["c"])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try #require(store.db.read { try $0.data(store.key) }) == original)
        #expect(try await workspace.existing("a").state == .running)
        #expect(try await workspace.existing("c").state == .absent)
        #expect(await runtime.current?.code == nil)
        #expect(try ContainerFiles.existing(in: home).map(\.service) == ["a"])
        _ = try await workspace.run(.down, selected: [])
    }


    @Test(arguments: [
        "broken",
        #"{"services":{"b":{"lan":"invalid"}}}"#,
        #"{"services":{"b":{"lan":"10.2.0.2"},"c":{"lan":"10.2.0.2"}}}"#,
    ])
    func invalidReservationsPreventAllocationButStillAllowDown(_ invalid: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        let services = ["a": spec(), "b": spec("10.2.0.2")]
        _ = try await workspace.run(.up, specs: services, selected: ["a"])
        try await workspace.shutdown()
        let store = try NetworkReservationStore(home: home, project: "demo")
        try store.db.update { try $0.write(store.key, Data(invalid.utf8)) }

        let restored = try await reopen()
        #expect(try await restored.existing("a").state == .stopped)
        await #expect(throws: Problem.self) { try await restored.run(.start, selected: []) }
        _ = try await restored.run(.down, selected: [])
        #expect(try store.db.read { try $0.data(store.key) } == nil)
    }

    @Test func subnetOnlyDeclarationIsSavedWithoutStartingThatNetwork() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        let automatic = Spec(image: "app", command: [], networks: [Attachment(NetworkConfig(name: "auto"))])
        let services = ["a": automatic, "b": spec()]
        _ = try await workspace.run(.up, specs: services, selected: ["a"])
        let store = try NetworkReservationStore(home: home, project: "demo")
        let json = String(decoding: try #require(store.db.read { try $0.data(store.key) }), as: UTF8.self)
        #expect(json.contains("10.2.0.0"))
        #expect(!json.contains("192.168.77"))
        #expect(!json.contains("not-for-reservations"))
        #expect(await runtime.networks.reservedSubnets() == ["10.2.0.0/29"])
        _ = try await workspace.run(.up, specs: ["a": automatic], selected: [])
        #expect(try store.db.read { try $0.data(store.key) } == nil)
        #expect(await runtime.networks.reservedSubnets().isEmpty)
        _ = try await workspace.run(.down, selected: [])
    }


    @Test func failedLaunchDoesNotPublishNewSubnetExclusions() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = try await reopen()
        let old = NetworkConfig(name: "old", subnet: "192.168.200.0/24")
        let new = NetworkConfig(name: "new", subnet: "192.168.201.0/24")
        _ = try await workspace.run(
            .up,
            specs: ["a": spec()],
            selected: [],
            source: .compose(unattached: [old])
        )
        await #expect(throws: Problem.self) {
            try await workspace.run(
                .up,
                specs: ["a": spec(), "b": spec(command: "fail-boot")],
                selected: [],
                source: .compose(unattached: [new])
            )
        }
        #expect(await runtime.networks.reservedSubnets() == ["10.2.0.0/29", "192.168.200.0/24"])
        try await workspace.shutdown()

        let restored = try await reopen()
        #expect(await runtime.networks.reservedSubnets() == ["10.2.0.0/29", "192.168.200.0/24"])
        _ = try await restored.run(.down, selected: [])
    }
}
