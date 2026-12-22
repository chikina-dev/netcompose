import Domain
import Foundation
import Orchestrator
import Testing

private let demo = Spec(image: "local/app", command: ["sleep", "30"])

private func withController(_ run: (Controller, FakeRuntime) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: dir, project: "lab", service: "server")
    let instance = try Controller(files: files, runtime: runtime)

    try await run(instance, runtime)

    try await instance.shutdown()
}


@Test func fileChangesSurviveStopAndNewControllerButNotDown() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let files = try ContainerFiles(home: home, project: "lab", service: "server")
    let runtime = FakeRuntime()
    let first = try Controller(files: files, runtime: runtime)

    try await first.apply(.up, spec: demo)
    _ = try await first.exec(["write", "marker"])

    try await first.apply(.stop)
    try await first.apply(.start)
    #expect(try await first.exec(["read"]).stdout == "marker")

    try await first.shutdown()

    let resumed = try Controller(files: files, runtime: runtime)
    try await resumed.apply(.start)
    #expect(try await resumed.exec(["read"]).stdout == "marker")

    try await resumed.apply(.down)
    try await resumed.apply(.up, spec: demo)
    #expect(try await resumed.exec(["read"]).stdout == "clean")

    try await resumed.apply(.down)
}


@Test func failedStartMayBeRetriedWithoutUnpackingAgain() async throws {
    try await withController { controller, runtime in
        try await controller.apply(.up, spec: demo)
        _ = try await controller.exec(["write", "unchanged"])
        try await controller.apply(.stop)

        await runtime.rejectLaunch(true)
        await #expect(throws: Problem.self) { try await controller.apply(.start) }
        #expect(await controller.state == .failed)

        await runtime.rejectLaunch(false)
        try await controller.apply(.up, spec: demo)
        #expect(try await controller.exec(["read"]).stdout == "unchanged")
    }
}


@Test func failedStopCannotStartASecondVMOrRemoveStorage() async throws {
    try await withController { controller, runtime in
        try await controller.apply(.up, spec: demo)
        let vm = try #require(await runtime.current)
        await vm.rejectStop(true)

        await #expect(throws: Problem.self) { try await controller.apply(.down) }
        await #expect(throws: Problem.self) { try await controller.apply(.up, spec: demo) }

        #expect(await runtime.launches == 1)
        #expect(try await vm.exec(["read"]).stdout == "clean")

        await vm.rejectStop(false)
        try await controller.apply(.down)
        #expect(await controller.state == .absent)
    }
}


@Test func concurrentUpIsIdempotentAndConfigDriftIsRejected() async throws {
    try await withController { controller, runtime in
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { try await controller.apply(.up, spec: demo) }
            }
            try await group.waitForAll()
        }

        let changed = Spec(image: demo.image, command: ["false"])
        await #expect(throws: Problem.self) { try await controller.apply(.up, spec: changed) }

        #expect(await controller.state == .running)
        #expect(await runtime.launches == 1)
    }
}


@Test func onFailureHonorsRetryLimitUsingControlledTime() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let files = try ContainerFiles(home: home, project: "lab", service: "job")
    let runtime = FakeRuntime()
    let controller = try Controller(files: files, runtime: runtime, retryDelay: { _ in })
    let job = Spec(image: demo.image, command: ["job"], restart: .onFailure(1))

    try await controller.apply(.up, spec: job)
    let vm = try #require(await runtime.current)
    await vm.exit(1)

    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while await runtime.launches < 2 && ContinuousClock.now < deadline { await Task.yield() }
    #expect(await runtime.launches == 2)

    let second = try #require(await runtime.current)
    await second.exit(7)
    while await controller.lastExit != 7 && ContinuousClock.now < deadline { await Task.yield() }

    #expect(await controller.state == .exited)
    #expect(await controller.lastExit == 7)
    #expect(await runtime.launches == 2)

    try await controller.apply(.down)
}


@Test func pathTraversalAndUnknownStateAreRejected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    for path in ["../lab", ".", "/tmp", "a/b", ""] {
        #expect(throws: Problem.self) { _ = try ContainerFiles(home: dir, project: path, service: "app") }
    }

    let nested = dir.appendingPathComponent("projects/lab/containers/web")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    for name in ["config.json", "rootfs.ext4"] {
        try Data("invalid".utf8).write(to: nested.appendingPathComponent(name))
    }

    let files = try ContainerFiles(home: dir, project: "lab", service: "web")
    #expect(throws: (any Error).self) { _ = try Controller(files: files, runtime: FakeRuntime()) }
    #expect(FileManager.default.fileExists(atPath: nested.path))
}


@Test func serviceNamesCannotAliasAnotherProjectsDiskThroughSymlinks() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }

    let project = home.appendingPathComponent("projects/lab")
    try fm.createDirectory(at: project, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: home.appendingPathComponent("projects/alias"), withDestinationURL: project)

    #expect(throws: (any Error).self) {
        let files = try ContainerFiles(home: home, project: "alias", service: "web")
        _ = try Controller(files: files, runtime: FakeRuntime())
    }
}
