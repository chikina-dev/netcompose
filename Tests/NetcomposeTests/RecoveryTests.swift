import Domain
import Foundation
import Images
import LocalAPI
import Networking
import SQLite3
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

private let app = Spec(image: "app", command: ["run"])
private let single = Attachment(NetworkConfig(name: "tiny", subnet: "10.1.0.0/30"))

@Test func rejectedRestartDoesNotStopHealthyPeers() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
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
        try await runner.submit(.restart, specs: nil, selected: [], members: ["db": db, "web": web])
    }

    #expect(await db.state == .failed)
    #expect(await webVM.code == nil)
    #expect(await runtime.launches == 2)

    try await db.apply(.down)
    try await web.apply(.down)
}


@Test(arguments: [false, true])
func interruptedRemovalCanBeRetried(afterRelaunch: Bool) async throws {
    let trial = try Evidence.Trial(["boundary/executed/obligation/repeat removal/reopen=\(afterRelaunch)"])
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }

    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "p", service: "one")
    let first = try Controller(files: files, runtime: runtime)
    let spec = Spec(image: "app", command: ["run"], restart: .always, networks: [single])

    try await first.apply(.up, spec: spec)
    try await first.apply(.stop)

    let parent = try files.directory.deletingLastPathComponent()
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: files.directory.path)
    await #expect(throws: (any Error).self) { try await first.apply(.down) }

    for item in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
    where item.hasDirectoryPath {
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
    }

    let retry: Controller
    if afterRelaunch {
        try await first.shutdown()
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        retry = try Controller(files: files, runtime: runtime)
        try await retry.restoreFixture()
        #expect(await runtime.launches == 1)
    } else {
        retry = first
    }

    let journal = RetirementJournal(home: home)
    try journal.purge(#require(try journal.pending().first), automatic: false)
    try await retry.apply(.down)
    try #require(await retry.state == .absent)
    try #require(try files.pendingOperations().isEmpty)
    try #require(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
    try trial.finish(.passed)

    let next = try Controller(
        files: ContainerFiles(home: home, project: "p", service: "other"),
        runtime: runtime
    )
    try await next.apply(.up, spec: spec)
    try await next.apply(.down)
}


@Test(arguments: [Action.stop, .down])
func stopSurvivesUnwritableIntent(action: Action) async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "p", service: "app")
    let controller = try Controller(files: files, runtime: runtime)
    let spec = Spec(image: "app", command: ["run"], restart: .unlessStopped)
    try await controller.apply(.up, spec: spec)
    let vm = try #require(await runtime.current)

    try blockIntentWrites(home, true)
    await #expect(throws: (any Error).self) { try await controller.apply(action) }
    try blockIntentWrites(home, false)

    #expect(await vm.code == 0)
    #expect(await controller.state == .failed)
    #expect(await controller.failure?.contains("stop intent") == true)
    #expect(try files.load()?.manuallyStopped == false)
    #expect(await runtime.launches == 1)

    try await controller.apply(action)
    if action == .stop {
        #expect(try files.load()?.manuallyStopped == true)
        #expect(await controller.state == .stopped)
        try await controller.apply(.down)
    }
    #expect(await controller.state == .absent)
}


@Test func failedStopReportsBothFailuresAndRetainsTheGuestForRetry() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "p", service: "app")
    let controller = try Controller(files: files, runtime: runtime)
    try await controller.apply(.up, spec: app)
    let vm = try #require(await runtime.current)

    await vm.rejectStop(true)
    try blockIntentWrites(home, true)
    await #expect(throws: Problem.self) { try await controller.apply(.down) }
    try blockIntentWrites(home, false)
    let failure = try #require(await controller.failure)
    #expect(failure.contains("stop intent"))
    #expect(failure.contains("VM shutdown unconfirmed"))
    #expect(await vm.code == nil)
    #expect(try files.load() != nil)

    await vm.rejectStop(false)
    try await controller.apply(.down)
    #expect(await vm.code == 0)
    #expect(try files.load() == nil)
}


@Test func restartChecksEveryDiskBeforeStoppingAnyGuest() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let runtime = FakeRuntime()
    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    _ = try await workspace.run(.up, specs: ["a": app, "b": app], selected: [])
    let last = try #require(await runtime.current)
    let files = try ContainerFiles(home: home, project: "p", service: "a")
    let disk = try files.directory.appendingPathComponent("rootfs.ext4")
    let original = home.appendingPathComponent("original")
    try fm.moveItem(at: disk, to: original)
    try fm.copyItem(at: original, to: disk)

    await #expect(throws: Problem.self) { try await workspace.run(.restart, selected: []) }
    #expect(await runtime.launches == 2)
    #expect(await last.code == nil)
    #expect(await workspace.status().map(\.state) == [.running, .running])

    try fm.removeItem(at: disk)
    try fm.moveItem(at: original, to: disk)
    _ = try await workspace.run(.down, selected: [])
}


@Test(arguments: [true, false])
func failedStartupReportsOnlyCommittedImageWork(cancelled: Bool) {
    let error: Error = cancelled ? CancellationError() : Problem("failed to bind")
    let output = Reports.launchFailure(error, prepared: ["Pulled base", "Built web, worker"])
    #expect(output.code != 0)
    #expect(output.stdout == "Pulled base\nBuilt web, worker\n")
    #expect(output.stderr.contains(cancelled ? "cancelled" : "failed to bind"))
    #expect(output.stderr.contains("Prepared images were kept"))
    #expect(output.identities == nil)
}


@Test func upRejectsSelectedConfigurationChangesBeforeBuilding() async throws {
    struct UnusedBuilder: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Build ran before configuration validation")
            throw Problem("Unexpected build")
        }
    }
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: UnusedBuilder())
    let runtime = FakeRuntime()
    let daemon = Daemon(home: home, runtime: runtime, catalog: catalog)
    try await daemon.restore(StartupCleanup.run(in: home))
    let request = Request(project: "p", service: "db", command: .lifecycle(.up, app))
    #expect(await daemon.handle(request).code == 0)

    let project = ProjectSpec(
        name: "p",
        services: [
            "web": Spec(image: "web", command: ["web"], dependsOn: ["db"]),
            "db": Spec(image: app.image, command: ["changed"]),
        ],
        sources: ["web": ImageSource(build: BuildRecipe(context: "/src", dockerfile: "/src/Dockerfile"))]
    )
    let up = Request(project: "p", service: "", command: .up(project, selected: ["web"], build: true))
    let result = await daemon.handle(up)
    #expect(result.code != 0)
    #expect(result.stderr.contains("db: command"))
    #expect(await runtime.launches == 1)
    try await daemon.shutdown()
}


@Test func projectStopContinuesAfterOneGuestRejectsShutdown() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = FakeRuntime()
    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    _ = try await workspace.single("a", action: .up, spec: app)
    let first = try #require(await runtime.current)
    _ = try await workspace.single("b", action: .up, spec: app)
    let second = try #require(await runtime.current)
    await second.rejectStop(true)

    do {
        _ = try await workspace.run(.stop, selected: [])
        Issue.record("Stop must identify the failed service")
    } catch {
        #expect(String(describing: error).contains("b: Injected stop failure"))
    }
    #expect(await first.code == 0)
    #expect(await second.code == nil)
    #expect(try await workspace.existing("a").state == .stopped)

    await second.rejectStop(false)
    _ = try await workspace.run(.stop, selected: [])
    #expect(await second.code == 0)
    _ = try await workspace.run(.down, selected: [])
}


@Test func interruptedDeletionDoesNotBlockProjectStop() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let runtime = FakeRuntime()
    let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
    let files = try ContainerFiles(home: home, project: "p", service: "db")
    _ = try await workspace.run(.up, specs: ["db": app, "web": app], selected: [])
    _ = try await workspace.run(.stop, selected: ["db"])

    let old = try files.directory
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old.path)
    await #expect(throws: RecoveryPending.self) { try await workspace.run(.down, selected: ["db"]) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path)

    let stopped = try await workspace.run(.stop, selected: [])
    #expect(stopped.map(\.service) == ["web"])
    #expect(stopped.first?.state == .stopped)
    #expect(try await workspace.existing("db").state == .absent)
    let journal = RetirementJournal(home: home)
    try journal.purge(#require(try journal.pending().first), automatic: false)
    _ = try await workspace.run(.down, selected: [])
    #expect(try ContainerFiles.existing(in: home).isEmpty)
}


@Test(arguments: [false, true])
func runningControllerRejectsClonedStorage(replaceDirectory: Bool) async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let runtime = FakeRuntime()
    let files = try ContainerFiles(home: home, project: "p", service: "app")
    let controller = try Controller(files: files, runtime: runtime)
    try await controller.apply(.up, spec: app)
    try await controller.apply(.stop)

    let original = home.appendingPathComponent("saved")
    let live = try replaceDirectory ? files.directory : files.directory.appendingPathComponent("rootfs.ext4")
    try fm.moveItem(at: live, to: original)
    try fm.copyItem(at: original, to: live)

    await #expect(throws: Problem.self) { try await controller.apply(.start) }
    await #expect(throws: Problem.self) { try await controller.apply(.down) }
    #expect(fm.fileExists(atPath: live.path))
    #expect(await runtime.launches == 1)

    guard fm.fileExists(atPath: live.path) else { return }
    try fm.removeItem(at: live)
    try fm.moveItem(at: original, to: live)
    try await controller.apply(.down)
}


@Test func removalAfterDaemonRestartRejectsReplacedDisk() async throws {
    let trial = try Evidence.Trial(["boundary/executed/obligation/repeat removal/replaced"])
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let files = try ContainerFiles(home: home, project: "test", service: "app")
    let runtime = FakeRuntime()
    let controller = try Controller(files: files, runtime: runtime)
    try await controller.apply(.up, spec: app)
    try await controller.apply(.stop)

    let directory = try files.directory

    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    await #expect(throws: (any Error).self) { try await controller.apply(.down) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    try await controller.shutdown()

    let disk = directory.appendingPathComponent("rootfs.ext4")
    let original = home.appendingPathComponent("original")
    try fm.moveItem(at: disk, to: original)
    try Data("replacement".utf8).write(to: disk)

    let restored = try Controller(files: files, runtime: runtime)
    let journal = RetirementJournal(home: home)
    let old = try #require(try journal.pending().first)
    #expect(throws: PendingDiskRemoval.self) { try journal.purge(old, automatic: false) }
    #expect(try journal.pending().first?.quarantined == true)
    #expect(try Data(contentsOf: disk) == Data("replacement".utf8))
    try fm.removeItem(at: disk)
    try fm.moveItem(at: original, to: disk)
    try journal.purge(old, automatic: false)
    try await restored.apply(.down)
    try #require(try journal.pending().isEmpty)
    try #require(try files.pendingOperations().isEmpty)
    try #require(try ContainerFiles.existing(in: home).isEmpty)
    try trial.finish(.passed)
}


@Test func failedBatchReturnsUnusedAndNewAllocationsOnly() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }

    let runtime = FakeRuntime()
    let runner = ProjectAdmission(runtime: runtime)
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

    _ = try await runner.submit(.up, specs: specs, selected: [names[0]], members: members)
    await #expect(throws: Problem.self) {
        try await runner.submit(.up, specs: specs, selected: [], members: members)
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

    _ = try await runner.submit(.down, specs: nil, selected: [], members: members)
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

    let path = try ContainerFiles(home: home, project: "p", service: "one").directory
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)
    await #expect(throws: (any Error).self) { try await instance.apply(.down) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)

    let original = home.appendingPathComponent("original")
    try fm.moveItem(at: path, to: original)
    try fm.createDirectory(at: path, withIntermediateDirectories: false)
    let marker = path.appendingPathComponent("keep")
    try Data("keep".utf8).write(to: marker)

    let journal = RetirementJournal(home: home)
    let old = try #require(try journal.pending().first)
    #expect(throws: PendingDiskRemoval.self) { try journal.purge(old, automatic: false) }
    #expect(try Data(contentsOf: marker) == Data("keep".utf8))
    await #expect(throws: Problem.self) { try await instance.apply(.up, spec: app) }

    try await instance.shutdown()
}


@Suite(.serialized, .timeLimit(.minutes(1)))
struct LifecycleCancellationTests {
    private let spec = Spec(image: "local/test", command: ["run"], restart: .unlessStopped)

    @Test(arguments: [false, true])
    func cancelledCreationNeverRestores(single: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let scope = LaunchScope()
        let files = try ContainerFiles(home: home, project: "test", service: "app")
        let app = try Controller(files: files, runtime: runtime, launches: scope)
        let peer = try Controller(
            files: ContainerFiles(home: home, project: "test", service: "db"),
            runtime: runtime,
            launches: scope
        )
        await runtime.pauseNextLaunch(after: single ? 0 : 1, service: single ? nil : "db")

        let spec = self.spec
        let task = Task {
            try await scope.run {
                if single {
                    try await app.apply(.up, spec: spec)
                } else {
                    _ = try await ProjectAdmission(runtime: runtime).submit(
                        .up,
                        specs: ["app": spec, "db": spec],
                        selected: [],
                        members: ["app": app, "db": peer]
                    )
                }
            }
        }
        try await runtime.waitForLaunch()
        let prior = await runtime.current
        if !single {
            #expect(await app.status.state == .starting)
            #expect(await app.interfaceSnapshot == nil)
            await #expect(throws: Problem.self) { try await app.exec(["read"]) }
        }

        // Simulate a restart while a prepared record is visible but not committed.
        let fresh = FakeRuntime()
        let restored = try Controller(files: files, runtime: fresh)
        try await restored.restoreFixture()
        #expect(await fresh.launches == 0)

        scope.close()
        await runtime.resumeLaunch()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        #expect(await app.state == .absent)
        #expect(await peer.state == .absent)
        if let prior { #expect(await prior.code == 0) }
    }


    @Test func cancelledStartKeepsDiskAndManualStop() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: spec)
        _ = try await app.exec(["write", "saved"])
        try await app.apply(.stop)

        await runtime.pauseNextLaunch()
        let task = Task { try await app.apply(.start) }
        try await runtime.waitForLaunch()
        task.cancel()
        await runtime.resumeLaunch()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await app.shutdown()

        let fresh = FakeRuntime()
        let restored = try Controller(files: files, runtime: fresh)
        try await restored.restoreFixture()
        #expect(await fresh.launches == 0)
        try await restored.apply(.start)
        #expect(try await restored.exec(["read"]).stdout == "saved")
        try await restored.apply(.down)
    }


    @Test func shutdownClosesDelayedRestartsBeforeDraining() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let scope = LaunchScope()
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "test", service: "job")
        let clock = ManualClock()
        let job = try Controller(files: files, runtime: runtime, launches: scope, clock: clock)

        try await job.apply(.up, spec: spec)
        let vm = try #require(await runtime.current)
        await vm.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        #expect(await job.status.restartPending)
        #expect(await job.status.followsLogs)
        _ = await scope.close().drain()
        #expect(clock.pending == 0)
        clock.advance(by: .seconds(10))
        await #expect(throws: CancellationError.self) { try await job.apply(.start) }
        #expect(await runtime.launches == 1)
        try await job.shutdown()
    }

    @Test(arguments: [false, true])
    func stopRetriesUnconfirmedRollbackWithoutActivatingTheDisk(named: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let workspace = Workspace(project: "p", home: home, runtime: runtime, launches: LaunchScope())
        let files = try ContainerFiles(home: home, project: "p", service: "first")
        let first = Spec(image: "app", command: ["run"], restart: .always, networks: [single])
        let second = Spec(image: "app", command: ["fail-boot"])
        await runtime.pauseNextLaunch(after: 1, service: "second")
        let task = Task {
            try await workspace.run(.up, specs: ["first": first, "second": second], selected: [])
        }
        try await runtime.waitForLaunch()
        let stranded = try #require(await runtime.current)
        await stranded.rejectStop(true)
        await runtime.resumeLaunch()
        await #expect(throws: Problem.self) { try await task.value }
        try #require(try files.load()?.pendingCreation == true)
        #expect(await stranded.code == nil)

        await stranded.rejectStop(false)
        _ = try await workspace.run(.stop, selected: named ? ["first"] : [])
        #expect(await stranded.code == 0)
        #expect(try files.load()?.pendingCreation == true)
        await #expect(throws: Problem.self) { try await workspace.run(.start, selected: ["first"]) }
        _ = try await workspace.single("replacement", action: .up, spec: first)
        _ = try await workspace.run(.down, selected: [])
    }


    @Test func failedPersistenceNeverSkipsGuestStop() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try ContainerFiles(home: home, project: "p", service: "first")
        let second = try ContainerFiles(home: home, project: "p", service: "second")
        let a = try Controller(files: first, runtime: runtime)
        let b = try Controller(files: second, runtime: runtime)
        await runtime.pauseNextLaunch(after: 1, service: "second")
        let runner = ProjectAdmission(runtime: runtime)
        let spec = self.spec
        let task = Task {
            try await runner.submit(
                .up,
                specs: ["first": spec, "second": spec],
                selected: [],
                members: ["first": a, "second": b]
            )
        }
        try await runtime.waitForLaunch()
        let guest = try #require(await runtime.current)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: first.directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.directory.path) }
        await runtime.rejectLaunch(true)
        await runtime.resumeLaunch()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(await guest.code == 0)
        #expect(await a.interfaceSnapshot == nil)
        #expect(await b.state == .absent)
    }


    @Test func aCompletedStartCannotBeUndoneByAStaleRollback() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "p", service: "first")
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: spec)
        try await app.apply(.stop)
        try await app.apply(.start)
        let guest = try #require(await runtime.current)

        #expect(await app.rollbackLaunch(TransactionID()).isEmpty)
        #expect(await guest.code == nil)
        #expect(await app.state == .running)
        #expect(try files.load()?.manuallyStopped == false)
        try await app.shutdown()
    }


    @Test(arguments: [false, true])
    func partialRestartRecoversPreviouslyRunningPeers(shutdown: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let scope = LaunchScope()
        let a = try Controller(
            files: ContainerFiles(home: home, project: "p", service: "a"),
            runtime: runtime,
            launches: scope
        )
        let b = try Controller(
            files: ContainerFiles(home: home, project: "p", service: "b"),
            runtime: runtime,
            launches: scope
        )
        try await a.apply(.up, spec: spec)
        let failing = try #require(await runtime.current)
        try await b.apply(.up, spec: spec)
        await failing.rejectStop(true)
        await runtime.pauseNextLaunch()
        let task = Task {
            try await ProjectAdmission(runtime: runtime).submit(
                .restart,
                specs: nil,
                selected: [],
                members: ["a": a, "b": b]
            )
        }
        try await runtime.waitForLaunch()
        if shutdown { scope.close() }
        await runtime.resumeLaunch()
        let results = try await #require(throws: ServiceResults.self) { try await task.value }
        #expect(results.code == 1)
        #expect(results.succeeded.map(\.service) == (shutdown ? [] : ["b"]))
        #expect(results.description.contains("a: Injected stop failure"))
        #expect(await b.status.state == (shutdown ? .failed : .running))
        #expect(await runtime.launches == (shutdown ? 2 : 3))
        await failing.rejectStop(false)
        try await a.shutdown()
        try await b.shutdown()
    }


    @Test(arguments: [false, true])
    func restartRecoversOnlyAfterIncompleteLaunchIsRetired(rejectStop: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: spec)
        _ = try await app.exec(["write", "original"])

        await runtime.interruptNextLaunch(rejectStop: rejectStop)
        await #expect(throws: (any Error).self) { try await app.apply(.restart) }
        let incomplete = try #require(await runtime.incompleteGuest)
        if rejectStop {
            #expect(await incomplete.code == nil)
            #expect(await runtime.launches == 2)
            #expect(await app.state == .failed)
            await incomplete.rejectStop(false)
        } else {
            #expect(await incomplete.code == 0)
            #expect(await runtime.launches == 3)
            #expect(await app.state == .running)
            #expect(try await app.exec(["read"]).stdout == "original")
        }
        try await app.apply(.down)
        #expect(await incomplete.code == 0)
    }


    @Test(.timeLimit(.minutes(1))) func automaticRestartCleansUpAnIncompleteLaunch() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let clock = ManualClock()
        let deliveries = AsyncStream<RestartTicket>.makeStream()
        defer { deliveries.continuation.finish() }
        var completed = deliveries.stream.makeAsyncIterator()
        let app = try Controller(
            files: files,
            runtime: runtime,
            clock: clock,
            delivery: { owner, ticket in
                await FixtureDeadlines.admit(owner, ticket: ticket, home: home)
                deliveries.continuation.yield(ticket)
            }
        )
        try await app.apply(.up, spec: spec)
        let first = try #require(await runtime.current)
        await runtime.interruptNextLaunch(rejectStop: false)
        await first.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))

        let ticket = try #require(await completed.next())
        try #require(await app.containerID == ticket.container)
        let incomplete = try #require(await runtime.incompleteGuest)
        #expect(await incomplete.code == 0)
        #expect(await app.state == .failed)
        #expect(await runtime.launches == 2)
        try await app.apply(.down)
    }


    @Test func failedBatchPreservesPendingRetryAndItsBudget() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "p", service: "a")
        let clock = ManualClock()
        let job = try Controller(files: files, runtime: runtime, clock: clock)
        let peer = try Controller(
            files: ContainerFiles(home: home, project: "p", service: "b"),
            runtime: runtime
        )
        let config = Spec(image: "job", command: ["job"], restart: .onFailure(1))
        try await job.apply(.up, spec: config)
        let vm = try #require(await runtime.current)
        await vm.exit(5)
        try await waitForExit(job, code: 5)
        let original = try #require(try await job.observe().exit?.retryAt)

        await #expect(throws: Problem.self) {
            try await ProjectAdmission(runtime: runtime).submit(
                .up,
                specs: ["a": config, "b": Spec(image: "bad", command: ["fail-boot"])],
                selected: [],
                members: ["a": job, "b": peer]
            )
        }

        let restored = try await job.observe()
        #expect(restored.exit?.code == 5)
        #expect(restored.exit?.retryAt == original)
        #expect(await job.status.restartPending)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let end = ContinuousClock.now + .seconds(3)
        while await runtime.launches < 3 && ContinuousClock.now < end { await Task.yield() }
        #expect(await runtime.launches == 3)
        let retry = try #require(await runtime.current)
        await retry.exit(6)
        try await waitForExit(job, code: 6)
        #expect(await !job.status.restartPending)
        try await job.apply(.down)
    }


    @Test func existingLogReaderWaitsForPublication() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "p", service: "app")
        let controller = try Controller(files: files, runtime: runtime)
        try await controller.apply(.up, spec: spec)
        let out = try files.directory.appendingPathComponent("stdout.log")
        try Data().write(to: out)
        try Data().write(to: files.directory.appendingPathComponent("stderr.log"))
        let (opened, reader, _) = try await controller.openLogs()

        await runtime.pauseNextLaunch()
        let restart = Task { try await controller.apply(.restart) }
        try await runtime.waitForLaunch()
        let message = Data("restarted".utf8)
        try message.write(to: out)
        #expect(try await controller.readLogs(reader, identity: opened.identity) == nil)
        #expect(try reader.offset() == 0)
        await runtime.resumeLaunch()
        try await restart.value
        #expect(try await controller.readLogs(reader, identity: opened.identity) == message)
        try await controller.apply(.down)
    }


    private func waitForExit(_ job: Controller, code: Int32) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while await job.lastExit != code && ContinuousClock.now < end { await Task.yield() }
        try #require(await job.lastExit == code)
    }
}


private func blockIntentWrites(_ home: URL, _ blocked: Bool) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(home.appendingPathComponent("metadata.db").path, &db) == SQLITE_OK)
    let sql =
        blocked
        ? """
        CREATE TRIGGER failIntent BEFORE INSERT ON records WHEN NEW.namespace LIKE 'containers/%'
        BEGIN SELECT RAISE(ABORT, 'intent unavailable'); END
        """ : "DROP TRIGGER failIntent"
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}
