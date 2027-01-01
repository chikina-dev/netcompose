import Domain
import Foundation
import LocalAPI
import Testing

@testable import Images
@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test func imageRemovalOutlivesTheFailedCommandUntilExplicitRetry() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/imageRetry"])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let catalog = try await fixture.makeCatalog(in: home)
        let digest = try await catalog.store.get(reference: fixture.image).digest
        let boot = BootConfig(spec: fixture.offline, digest: digest, arguments: ["run"])
        let files = try app
        let pending = try await files.prepare(boot, runtime: FakeRuntime())
        _ = try files.activatedFixture(pending)
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: ManualClock())
        try await daemon.restore(StartupCleanup.run(in: home))
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        let service = ServiceHome(home)
        let images = home.appendingPathComponent("images")
        let down = fixture.request(.down(["app"], .all))
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: images.path)
        let failed = await daemon.handle(down)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: images.path)
        try #require(failed.code == 1 && failed.stderr.contains("Image cleanup failed"))
        let id = try #require(failed.operationID)
        let store = LocalStorage(home: home)
        try #require(try store.result(id)?.code == 1)
        try #require(try store.unfinishedRequests().isEmpty)
        try #require(try files.load() == nil)
        try #require(try RetirementJournal(home: home).pending().isEmpty)
        let image = ImageUse(project: "demo", service: "app", boot: boot)
        try #require(try journal.read() == [image])
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains("pending operations 1,"))
        try #require(!report.stdout.contains("demo: Healthy"))
        try #require(report.stdout.contains("demo") && report.stdout.lowercased().contains("image"))
        try #require(try service.hasPendingWork())
        try await daemon.shutdown()

        // Reopen the store, without implicitly reinstalling the missing tag.
        let reopened = try ImageCatalog(path: images, builder: NoContinuityBuild())
        let next = Daemon(home: home, runtime: FakeRuntime(), catalog: reopened, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        for target in await next.discoverWork(.durable) { _ = await next.review(target) }
        try #require(try journal.read() == [image])
        try #require(try await reopened.store.get(reference: fixture.image).digest == digest)
        try #require(try service.hasPendingWork())
        let retry = await next.handle(down)
        try #require(retry.code == 0, "\(retry.stderr)")
        try #require(try await reopened.store.getOrNil(reference: fixture.image) == nil)
        try #require(try journal.read().isEmpty)
        try #require(try store.result(id)?.code == 1)
        let settled = try await send(.health, to: next)
        try #require(settled.stdout.contains("pending operations 0,"))
        try #require(try !service.hasPendingWork())
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func unknownStagingDirectoryIsOneUnresolvedQuarantine() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/unknownStaging"])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let id = ContainerID()
        let stage = try app.root.appendingPathComponent(".creating-\(id)")
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let bytes = Data("unregistered disk".utf8)
        let file = stage.appendingPathComponent("rootfs.ext4")
        try bytes.write(to: file)
        let service = ServiceHome(home)
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock())
        let store = LocalStorage(home: home)
        try #require(try store.disks.staging().isEmpty)
        for target in await daemon.discoverWork(.durable) { _ = await daemon.review(target) }
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains("@disk/\(id): Quarantined"))
        try #require(report.stdout.contains("pending operations 1, isolated projects 1"))
        try #require(try service.hasPendingWork())
        try #require(try Data(contentsOf: file) == bytes)
        // A human has moved the unowned directory out of managed storage.
        let preserved = home.appendingPathComponent("preserved")
        try manager.moveItem(at: stage, to: preserved)
        for target in await daemon.discoverWork(.durable) { _ = await daemon.review(target) }
        let current = try await send(.health, to: daemon)
        try #require(current.stdout.contains("pending operations 0, isolated projects 0"))
        try #require(try !service.hasPendingWork())
        try await daemon.shutdown()
        let next = Daemon(
            home: home,
            runtime: FakeRuntime(),
            catalog: await daemon.catalog,
            clock: ManualClock()
        )
        try await next.restore(StartupCleanup.run(in: home))
        let settled = try await send(.health, to: next)
        try #require(settled.stdout.contains("pending operations 0, isolated projects 0"))
        try #require(!settled.stdout.contains(id.description))
        try #require(try !service.hasPendingWork())
        try #require(try Data(contentsOf: preserved.appendingPathComponent("rootfs.ext4")) == bytes)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}

private struct NoContinuityBuild: Builder {
    func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
        throw Problem("Unexpected build during image removal")
    }
}
