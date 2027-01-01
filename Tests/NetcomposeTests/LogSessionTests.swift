import Domain
import Foundation
import Images
import LocalAPI
import Session
import Synchronization
import Testing

@testable import Application
@testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

struct LogSessionTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let spec = Spec(image: "test", command: ["run"])

    private struct UnusedBuilder: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Unexpected build")
        }
    }

    private func createLogs() throws -> URL {
        let files = try ContainerFiles(home: home, project: "p", service: "app")
        let out = try files.directory.appendingPathComponent("stdout.log")
        try Data("begin".utf8).write(to: out)
        try Data("error".utf8).write(to: files.directory.appendingPathComponent("stderr.log"))
        return out
    }


    @Test func snapshotEndsEvenWhenNewOutputArrivesDuringDelivery() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = Workspace(project: "p", home: home, runtime: FakeRuntime(), launches: LaunchScope())
        _ = try await workspace.single("app", action: .up, spec: spec)
        let file = try createLogs()
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()

        let selection = LogSelection(workspace: workspace, services: ["app"], matching: nil, attached: false)
        let session = try await LogSession(selection)
        let received = Mutex([String]())
        let io = SessionIO { bytes, _ in
            let text = String(decoding: bytes, as: UTF8.self)
            received.withLock { $0.append(text) }
            if text == "begin" { try writer.write(contentsOf: Data("later".utf8)) }
        }
        try await session.send(to: io, follow: false)
        #expect(received.withLock { $0 } == ["begin", "error"])
        try await session.send(to: io, follow: false)
        #expect(received.withLock { $0 } == ["begin", "error", "later"])
        try await workspace.shutdown()
    }


    @Test func attachmentOnlyAuthorizesTheOpenedServices() throws {
        let trial = try Evidence.Trial(["boundary/constructed/log selection -> bound stop targets"])
        let project = Workspace(project: "p", home: home, runtime: FakeRuntime(), launches: LaunchScope())
        let id = UUID()
        let expected = ["app": id]
        let watching = LogSelection(
            workspace: project,
            services: ["app"],
            matching: expected,
            attached: false
        )
        let attached = LogSelection(workspace: project, services: ["app"], matching: expected, attached: true)
        let scoped = LogSelection(workspace: project, services: ["app"], matching: nil, attached: true)

        try #require(!watching.permitsStop(expected))
        try #require(!attached.permitsStop([:]))
        try #require(!attached.permitsStop(["app": UUID()]))
        try #require(!scoped.permitsStop(["other": id]))
        try #require(attached.permitsStop(expected))
        try trial.finish(.passed)
    }


    @Test(arguments: [true, false])
    func writeFailureBeforeReadSideDisconnect(attached: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: UnusedBuilder())
        let runtime = FakeRuntime()
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let up = Request(project: "p", service: "app", command: .lifecycle(.up, spec))
        let started = await daemon.handle(up)
        let vm = try #require(await runtime.current)
        _ = try createLogs()

        let logs = Request(
            project: "p",
            service: "",
            command: .logs(["app"], follow: true, attached: attached),
            identities: attached ? started.identities : nil
        )
        let channel = SessionIO { _, _ in throw POSIXError(.EPIPE) }
        _ = await daemon.endpoint.streams.stream(logs, io: channel)
        #expect(channel.disconnected)
        #expect(await vm.code == (attached ? 0 : nil))
        try await daemon.shutdown()
    }

    @Test func attachmentFailureStopsOnlyTheVerifiedOriginalOwner() async throws {
        let trial = try Evidence.Trial(["boundary/executed/foreground/failed log open"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: UnusedBuilder())
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let up = Request(project: "p", service: "app", command: .lifecycle(.up, spec))
        let first = await daemon.handle(up)
        let original = try #require(await runtime.current)
        let identities = try #require(first.identities)
        let logs = Request(
            project: "p",
            service: "",
            command: .logs(["app"], follow: true, attached: true),
            identities: identities
        )
        try #require(await daemon.endpoint.streams.stream(logs, io: SessionIO { _, _ in }) != 0)
        try #require(await original.code == 0)
        let down = Request(project: "p", service: "app", command: .lifecycle(.down, nil))
        try #require(await daemon.handle(down).code == 0)
        try #require(await daemon.handle(up).code == 0)
        let replacement = try #require(await runtime.current)
        _ = try createLogs()
        try #require(await daemon.endpoint.streams.stream(logs, io: SessionIO { _, _ in }) != 0)
        try #require(await replacement.code == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
