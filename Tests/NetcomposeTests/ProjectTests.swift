import Domain
import Foundation
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Test func startKeepsSuccessAndSkipsOnlyFailedDependencies() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
    var members = [String: Controller]()
    let specs = [
        "a": Spec(image: "app", command: ["start"]),
        "b": Spec(image: "app", command: ["fail-boot"]),
        "c": Spec(image: "app", command: ["start"], dependsOn: ["b"]),
        "d": Spec(image: "app", command: ["start"]),
    ]
    for (name, spec) in specs {
        let files = try ContainerFiles(home: home, project: "demo", service: name)
        let record = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        _ = try files.activatedFixture(record)
        members[name] = try Controller(files: files, runtime: runtime)
    }

    do {
        _ = try await runner.submit(.start, specs: nil, selected: [], members: members)
        Issue.record("The failed service should have been reported")
    } catch let result as ServiceResults {
        #expect(result.code == 1)
        #expect(result.succeeded.map(\.service) == ["a", "d"])
        #expect(result.description.contains("b: Injected start failure"))
        #expect(result.description.contains("c skipped"))
    }
    #expect(await runtime.launchRequests == 3)
    #expect(await members["a"]?.state == .running)
    #expect(await members["d"]?.state == .running)
    #expect(await members["c"]?.state == .stopped)
    for member in members.values { try await member.shutdown() }
}


@Test func projectChecksAllDriftBeforeStartingAdditionalVMs() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
    let members = try Dictionary(
        uniqueKeysWithValues: ["api", "db"].map {
            let files = try ContainerFiles(home: home, project: "demo", service: $0)
            return ($0, try Controller(files: files, runtime: runtime))
        }
    )

    let db = Spec(image: "local/db", command: ["db"])
    try await members["db"]?.apply(.up, spec: db)

    let spec = Spec(image: "local/app", command: ["server"])
    let changed = Spec(image: "local/db", command: ["other"])

    await #expect(throws: Problem.self) {
        try await runner.submit(.up, specs: ["api": spec, "db": changed], selected: [], members: members)
    }

    #expect(await runtime.launches == 1)
    #expect(await members["api"]?.state == .absent)
    #expect(await members["db"]?.state == .running)

    _ = try await runner.submit(.down, specs: nil, selected: [], members: members)
}


@Test func dependencyOrderFixedFirstAndReverseShutdown() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
    let members = try Dictionary(
        uniqueKeysWithValues: ["one", "two"].map {
            let files = try ContainerFiles(home: home, project: "lab", service: $0)
            return ($0, try Controller(files: files, runtime: runtime))
        }
    )

    let lan = NetworkConfig(name: "lan", subnet: "172.29.231.0/24")
    let specs = [
        "one": Spec(image: "app", command: ["a"], networks: [Attachment(lan)]),
        "two": Spec(
            image: "app",
            command: ["b"],
            networks: [Attachment(lan, ip: "172.29.231.2")],
            dependsOn: ["one"]
        ),
    ]

    let result = try await runner.submit(.up, specs: specs, selected: [], members: members)

    #expect(result.map(\.service) == ["one", "two"])
    #expect(result.allSatisfy { $0.state == .running })
    #expect(await members["one"]?.interfaceSnapshot?.1.first?.ip == "172.29.231.3")

    _ = try await runner.submit(.up, specs: specs, selected: [], members: members)
    #expect(await runtime.launches == 2)

    let cleared = try await runner.submit(.down, specs: nil, selected: [], members: members)
    #expect(cleared.map(\.service) == ["two", "one"])
    #expect(cleared.allSatisfy { $0.state == .absent })
}


@Test func projectPartialBootFailureLeavesExistingServiceAlone() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
    let members = try Dictionary(
        uniqueKeysWithValues: ["api", "db", "z"].map {
            let files = try ContainerFiles(home: home, project: "demo", service: $0)
            return ($0, try Controller(files: files, runtime: runtime))
        }
    )

    let service = Spec(image: "app", command: ["test"])
    try await members["db"]?.apply(.up, spec: service)
    let specs = ["api": service, "db": service, "z": Spec(image: "app", command: ["fail-boot"])]

    await #expect(throws: Problem.self) {
        try await runner.submit(.up, specs: specs, selected: [], members: members)
    }

    #expect(await members["api"]?.state == .absent)
    #expect(await members["db"]?.state == .running)
    #expect(await members["z"]?.state == .absent)
    #expect(try ContainerFiles.existing(in: home).map(\.service) == ["db"])

    _ = try await runner.submit(.down, specs: nil, selected: [], members: members)
}


@Test func targetedUpCannotStealStaticAddressFromUnstartedService() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
    let members = try Dictionary(
        uniqueKeysWithValues: ["dynamic", "fixed"].map {
            let files = try ContainerFiles(home: home, project: "lab", service: $0)
            return ($0, try Controller(files: files, runtime: runtime))
        }
    )

    let lan = NetworkConfig(name: "lan", subnet: "10.0.0.0/24")
    let specs = [
        "dynamic": Spec(image: "app", command: [], networks: [Attachment(lan)]),
        "fixed": Spec(image: "app", command: [], networks: [Attachment(lan, ip: "10.0.0.2")]),
    ]

    _ = try await runner.submit(.up, specs: specs, selected: ["dynamic"], members: members)

    #expect(await members["dynamic"]?.interfaceSnapshot?.1.first?.ip == "10.0.0.3")
    #expect(await members["fixed"]?.state == .absent)

    _ = try await runner.submit(.up, specs: specs, selected: [], members: members)
    _ = try await runner.submit(.down, specs: nil, selected: [], members: members)
}
