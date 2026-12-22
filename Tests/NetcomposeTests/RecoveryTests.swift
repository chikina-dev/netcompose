import Domain
import Foundation
import Networking
import Orchestrator
import Testing

private let app = Spec(image: "app", command: ["run"])
private let single = Attachment(NetworkConfig(name: "tiny", subnet: "10.1.0.0/30"))

@Test func rejectedRestartDoesNotStopHealthyPeers() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectRunner(runtime: runtime)
    let db = try Controller(files: ContainerFiles(home: home, project: "p", service: "db"), runtime: runtime)
    let web = try Controller(
        files: ContainerFiles(home: home, project: "p", service: "web"),
        runtime: runtime
    )

    try await db.apply(.up, spec: app)
    try await db.apply(.stop)

    await runtime.rejectLaunch(true)
    await #expect(throws: Problem.self) { try await db.apply(.start) }
    await runtime.rejectLaunch(false)

    try await web.apply(.up, spec: app)
    let webVM = try #require(await runtime.current)

    await #expect(throws: Problem.self) { try await db.apply(.restart) }
    await #expect(throws: Problem.self) {
        try await runner.run(.restart, specs: nil, selected: [], members: ["db": db, "web": web])
    }

    #expect(await db.state == .failed)
    #expect(await webVM.code == nil)
    #expect(await runtime.launches == 2)

    try await db.apply(.down)
    try await web.apply(.down)
}


@Test(arguments: [false, true])
func interruptedRemovalCanBeRetried(afterRelaunch: Bool) async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "p", service: "one")
    let first = try Controller(files: files, runtime: runtime)
    let spec = Spec(image: "app", command: ["run"], restart: .always, networks: [single])

    try await first.apply(.up, spec: spec)
    try await first.apply(.stop)

    let parent = home.appendingPathComponent("projects/p/containers")
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.appendingPathComponent("one").path)
    await #expect(throws: (any Error).self) { try await first.apply(.down) }

    for item in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
    where item.hasDirectoryPath {
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
    }

    let retry: Controller
    if afterRelaunch {
        try await first.shutdown()
        #expect(try ContainerFiles.existing(in: home).map(\.service) == ["one"])
        retry = try Controller(files: files, runtime: runtime)
        try await retry.restore()
        #expect(await runtime.launches == 1)
    } else {
        retry = first
    }

    try await retry.apply(.down)
    #expect(await retry.state == .absent)
    #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)

    let next = try Controller(
        files: ContainerFiles(home: home, project: "p", service: "other"),
        runtime: runtime
    )
    try await next.apply(.up, spec: spec)
    try await next.apply(.down)
}


@Test func failedBatchReturnsUnusedAndNewAllocationsOnly() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectRunner(runtime: runtime)
    let lan = NetworkConfig(name: "lan", subnet: "172.16.8.0/29")
    let names = ["a-existing", "b-created", "c-failure", "d-pending"]

    var members = [String: Controller]()
    var specs = [String: Spec]()
    for (i, id) in names.enumerated() {
        let files = try ContainerFiles(home: home, project: "lab", service: id)
        members[id] = try Controller(files: files, runtime: runtime)
        specs[id] = Spec(
            image: "test",
            command: [i == 2 ? "fail-boot" : "run"],
            networks: [Attachment(lan, ip: "172.16.8.\(i+2)")]
        )
    }

    _ = try await runner.run(.up, specs: specs, selected: [names[0]], members: members)
    await #expect(throws: Problem.self) {
        try await runner.run(.up, specs: specs, selected: [], members: members)
    }

    #expect(await members[names[0]]?.state == .running)
    #expect(try ContainerFiles.existing(in: home).map(\.service) == [names[0]])

    let other = Owner(project: "lab", service: "free")
    await #expect(throws: Problem.self) {
        try await runtime.networks.reserve([other: [Attachment(lan, ip: "172.16.8.2")]])
    }

    for ip in 3...5 {
        let lease = try #require(
            try await runtime.networks.reserve([other: [Attachment(lan, ip: "172.16.8.\(ip)")]])[other]
        )
        await runtime.networks.release(lease)
    }

    _ = try await runner.run(.down, specs: nil, selected: [], members: members)
}


@Test func deletionReceiptNeverRemovesAReplacement() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }

    let instance = try Controller(
        files: ContainerFiles(home: home, project: "p", service: "one"),
        runtime: FakeRuntime()
    )
    try await instance.apply(.up, spec: app)
    try await instance.apply(.stop)

    let path = home.appendingPathComponent("projects/p/containers/one")
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)
    await #expect(throws: (any Error).self) { try await instance.apply(.down) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)

    let original = home.appendingPathComponent("original")
    try fm.moveItem(at: path, to: original)
    try fm.createDirectory(at: path, withIntermediateDirectories: false)
    let marker = path.appendingPathComponent("keep")
    try Data("keep".utf8).write(to: marker)

    await #expect(throws: Problem.self) { try await instance.apply(.down) }
    #expect(try Data(contentsOf: marker) == Data("keep".utf8))
    await #expect(throws: Problem.self) { try await instance.apply(.up, spec: app) }

    try await instance.shutdown()
}
