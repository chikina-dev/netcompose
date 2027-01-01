import Domain
import Foundation
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Test func noVMOrDiskWhenNetworkAcquisitionFails() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "lab", service: "api")
    let instance = try Controller(files: files, runtime: runtime)

    let spec = Spec(
        image: "test",
        command: ["test"],
        networks: [
            Attachment(NetworkConfig(name: "first", subnet: "10.1.0.0/24")),
            Attachment(NetworkConfig(name: "busy", subnet: "10.2.0.0/24")),
        ]
    )

    await #expect(throws: Problem.self) { try await instance.apply(.up, spec: spec) }

    #expect(await runtime.launches == 0)
    #expect(try ContainerFiles.existing(in: home).isEmpty)
    #expect(await instance.state == .absent)
}


@Test func stopReleasesLeaseAndPreservesTheFixedReservation() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()

    func controller(_ name: String) throws -> Controller {
        try Controller(files: ContainerFiles(home: home, project: "demo", service: name), runtime: runtime)
    }

    let first = try controller("one")
    let next = try controller("two")
    let attachment = Attachment(NetworkConfig(name: "lan", subnet: "172.20.0.0/24"), ip: "172.20.0.2")
    let spec = Spec(image: "app", command: ["test"], networks: [attachment])

    try await first.apply(.up, spec: spec)
    let mac = try #require(await first.interfaceSnapshot?.1.first?.mac)
    let vm = try #require(await runtime.current)

    await vm.rejectStop(true)
    await #expect(throws: Problem.self) { try await first.apply(.down) }
    await #expect(throws: Problem.self) { try await next.apply(.up, spec: spec) }

    await vm.rejectStop(false)
    try await first.apply(.stop)
    #expect(await first.interfaceSnapshot == nil)
    let afterStop = try await runtime.networkService.inspect()
    #expect(afterStop.leases[first.owner] == nil)
    await #expect(throws: Problem.self) { try await next.apply(.up, spec: spec) }

    try await first.apply(.start)
    #expect(await first.interfaceSnapshot?.1.first?.mac == mac)

    try await first.apply(.down)
    try await next.apply(.up, spec: spec)
    #expect(await next.interfaceSnapshot?.1.first?.ip == "172.20.0.2")
    try await next.apply(.down)
}


@Test func downDuringStartupWaitsAndFreesItsLease() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "lab", service: "server")
    let instance = try Controller(files: files, runtime: runtime)
    let link = Attachment(NetworkConfig(name: "tiny", subnet: "172.18.1.0/30"))
    let spec = Spec(image: "app", command: ["test"], networks: [link])

    await runtime.pauseNextLaunch()
    let up = Task { try await instance.apply(.up, spec: spec) }
    try await runtime.waitForLaunch()
    #expect(await instance.state == .starting)

    let down = Task { try await instance.apply(.down) }
    let other = Owner(project: "lab", service: "peer")
    await #expect(throws: Problem.self) { try await runtime.networks.reserve([other: [link]]) }

    await runtime.resumeLaunch()
    try await up.value
    try await down.value

    #expect(await instance.state == .absent)
    let reused = try await runtime.networks.reserve([other: [link]])
    #expect(reused[other]?.links.first?.ip == "172.18.1.2")
}


@Test func failedBootRollsBackAllNewAddresses() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "lab", service: "server")
    let instance = try Controller(files: files, runtime: runtime)

    let requests = [
        Attachment(NetworkConfig(name: "one", subnet: "10.10.0.0/30")),
        Attachment(NetworkConfig(name: "two", subnet: "10.11.0.0/30")),
    ]

    await runtime.rejectLaunch(true)
    await #expect(throws: Problem.self) {
        try await instance.apply(.up, spec: Spec(image: "app", command: ["test"], networks: requests))
    }

    let other = Owner(project: "lab", service: "peer")
    let reused = try await runtime.networks.reserve([other: requests])
    #expect(reused[other]?.links.count == 2)

    try await instance.apply(.down)
}


@Test func unavailableNetworkDoesNotPreventIndependentRestoresOrConsumeFixedIPs() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = FakeRuntime()
    let lan = NetworkConfig(name: "lan", subnet: "10.1.0.0/29")
    let busy = NetworkConfig(name: "busy", subnet: "10.2.0.0/29")
    let services: [String: [Domain.Attachment]] = [
        "app": [Attachment(lan)],
        "broken": [Attachment(lan, ip: "10.1.0.2"), Attachment(busy)],
        "fixed": [Attachment(lan, ip: "10.1.0.3")],
        "offline": [],
    ]

    for (name, links) in services {
        let files = try ContainerFiles(home: home, project: "p", service: name)
        let spec = Spec(image: "app", command: ["run"], restart: .always, networks: links)
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        _ = try files.activatedFixture(pending)
    }
    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    let plan = try await workspace.planRestoration(ContainerFiles.existing(in: home))
    _ = try await ResourceInventory.reconcile([plan], networks: runtime.networks, mode: .startup)
    #expect(try await workspace.existing("app").interfaceSnapshot?.1.first?.ip == "10.1.0.4")
    #expect(try await workspace.existing("fixed").interfaceSnapshot?.1.first?.ip == "10.1.0.3")
    #expect(try await workspace.existing("offline").state == .running)
    #expect(try await workspace.existing("broken").state == .stopped)
    #expect(await runtime.launches == 3)

    _ = try await workspace.run(.down, selected: [])
    #expect(try ContainerFiles.existing(in: home).isEmpty)
}


@Test(arguments: [false, true])
func targetedUpRespectsUnallocatedSavedAddresses(standalone: Bool) async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = FakeRuntime()
    let lan = NetworkConfig(name: "lan", subnet: "10.1.0.0/29")
    let busy = NetworkConfig(name: "busy", subnet: "10.2.0.0/29")
    let fixed = Attachment(lan, ip: "10.1.0.2")
    let saved = Spec(image: "app", command: ["run"], networks: [fixed, Attachment(busy)])
    let files = try ContainerFiles(home: home, project: "p", service: "blocked")
    let pending = try await files.prepare(runtime.resolve(saved), runtime: runtime)
    _ = try files.activatedFixture(pending)

    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    let plan = try await workspace.planRestoration([files])
    _ = try await ResourceInventory.reconcile([plan], networks: runtime.networks, mode: .startup)
    func start(_ name: String, _ link: Domain.Attachment) async throws {
        let spec = Spec(image: "app", command: ["run"], networks: [link])
        if standalone {
            _ = try await workspace.single(name, action: .up, spec: spec)
        } else {
            _ = try await workspace.run(.up, specs: [name: spec], selected: [name])
        }
    }

    await #expect(throws: Problem.self) { try await start("conflict", fixed) }
    #expect(await runtime.launches == 0)
    _ = try await workspace.run(.down, selected: ["conflict"])

    try await start("dynamic", Attachment(lan))
    #expect(try await workspace.existing("dynamic").interfaceSnapshot?.1.first?.ip == "10.1.0.3")
    _ = try await workspace.run(.down, selected: ["blocked"])
    try await start("free", fixed)
    #expect(try await workspace.existing("free").interfaceSnapshot?.1.first?.ip == "10.1.0.2")
    _ = try await workspace.run(.down, selected: [])
}


@Test func selectedUpCanClaimAnAddressAfterItsDynamicLeaseIsReleased() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = FakeRuntime()
    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    let lan = NetworkConfig(name: "lan", subnet: "10.1.0.0/29")
    let automatic = Spec(image: "app", command: ["run"], networks: [Attachment(lan)])
    let fixed = Spec(image: "app", command: ["run"], networks: [Attachment(lan, ip: "10.1.0.2")])
    _ = try await workspace.single("resident", action: .up, spec: automatic)
    let desired = ["resident": automatic, "fixed": fixed]

    for selected: [String] in [["fixed"], ["resident"], []] {
        do {
            try await workspace.preflightUp(desired, selected: selected)
            Issue.record("An existing lease must be checked before building")
        } catch {
            #expect(String(describing: error).contains("resident"))
            #expect(String(describing: error).contains("10.1.0.2"))
        }
    }
    _ = try await workspace.run(.stop, selected: ["resident"])
    try await workspace.preflightUp(desired, selected: ["fixed"])
    _ = try await workspace.run(.down, selected: ["resident"])
    try await workspace.preflightUp(desired, selected: ["fixed"])
}
