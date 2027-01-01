import Domain
import Foundation
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct StorageAccessTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func observingAnInterruptedCreationCannotReissueLaunchAuthority() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        let disk = try await files.prepareDisk(boot, using: runtime)
        let snapshot = files.observeStorage()
        guard case .blocked(.unfinished(let record)) = snapshot else {
            throw Problem("Expected unfinished disk")
        }
        #expect(record.id == disk.id)

        var restored = ControllerLifecycle(snapshot)
        do {
            _ = try restored.reserve(UUID())
            Issue.record("A snapshot granted permission to launch")
        } catch is Problem {}
        let app = try Controller(files: files, runtime: runtime)
        await #expect(throws: Problem.self) { try await app.apply(.start) }
        #expect(await runtime.launchRequests == 0)

        let folder = try files.directory(for: record)
        try FileManager.default.moveItem(at: folder, to: home.appendingPathComponent("missing"))
        guard case .blocked(.unverified) = files.observeStorage() else {
            throw Problem("Missing disk treated as absent")
        }
        #expect(throws: Problem.self) { _ = try files.inspect() }
        #expect(throws: Problem.self) { _ = try files.directory(for: record) }
    }

    @Test func everyLogReaderAndWriterRequiresExclusiveFileIdentity() throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/logLinks"])
        let manager = FileManager.default
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let file = home.appendingPathComponent("stdout.log")
        let link = home.appendingPathComponent("other")
        try Data("first".utf8).write(to: file)
        let modes: [LogAccess] = [.read, .append, .checkpoint, .restore]
        try manager.linkItem(at: file, to: link)
        for mode in modes {
            try #require(throws: Problem.self) { try mode.open(file) }
        }
        try #require(try Data(contentsOf: link) == Data("first".utf8))
        try manager.removeItem(at: link)
        for mode in modes { try mode.open(file).close() }
        try trial.finish(.passed)
    }

    @Test func detachedExecutionRefusesAReplacedDirectory() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/detachedDisk"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let member = try Controller(files: files, runtime: FakeRuntime())
        try await member.apply(.up, spec: Spec(image: "app", command: ["run"]))
        let folder = try files.directory
        let saved = home.appendingPathComponent("saved")
        let manager = FileManager.default
        try manager.moveItem(at: folder, to: saved)
        try manager.copyItem(at: saved, to: folder)
        let disk = folder.appendingPathComponent("rootfs.ext4")
        let original = try Data(contentsOf: disk)
        try await #require(throws: Problem.self) {
            _ = try await member.execute(["write", "replaced"], mode: .detached)
        }
        try #require(try Data(contentsOf: disk) == original)

        try manager.moveItem(at: folder, to: home.appendingPathComponent("replacement"))
        try manager.moveItem(at: saved, to: folder)
        try #require(try await member.execute(["write", "current"], mode: .detached) == 0)
        try #require(try Data(contentsOf: disk) == Data("current".utf8))
        try await member.shutdown()
        try trial.finish(.passed)
    }

    @Test func replacementDuringUnpackIsNeverPublishedOrDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let boot = await FakeRuntime().resolve(Spec(image: "app", command: ["run"]))
        let unpacker = ReplacingUnpacker(home: home)
        await #expect(throws: Problem.self) { _ = try await files.prepareDisk(boot, using: unpacker) }
        #expect(try files.db.read { try $0.get(files.index) } == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: files.root.path)
        let name = try #require(names.first)
        #expect(names.count == 1 && name.hasPrefix(".creating-"))
        let replacement = files.root.appendingPathComponent(name).appendingPathComponent("rootfs.ext4")
        #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
    }
}

private struct ReplacingUnpacker: DiskUnpacker {
    let home: URL

    func unpack(_ config: BootConfig, to output: DiskDestination) throws -> FileHandle {
        let disk = output.path
        let stage = disk.deletingLastPathComponent()
        try FileManager.default.moveItem(at: stage, to: home.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data("replacement".utf8).write(to: disk)
        return try FileHandle(forReadingFrom: disk)
    }
}
