import Domain
import Foundation
import Networking
import Orchestrator
import Testing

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


@Test func stopRetainsLeaseAndFailedStopCannotFreeAnotherOwnersIP() async throws {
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
    let timeout = ContinuousClock.now.advanced(by: .seconds(3))
    while !(await runtime.isPaused) && ContinuousClock.now < timeout { await Task.yield() }

    try #require(await runtime.isPaused)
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
