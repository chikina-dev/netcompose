import Domain
import Foundation
import Images
import LocalAPI
import TestModel
import Testing

@testable import AppleRuntime
@testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

@Suite(.timeLimit(.minutes(1)))
struct BuilderVMTests {
    @Test func cacheRequiresCleanRequestedExit() {
        #expect(BuilderMachine.canCommitCache(saveCache: true, terminated: true, exitCode: 0))
        #expect(!BuilderMachine.canCommitCache(saveCache: false, terminated: true, exitCode: 0))
        #expect(!BuilderMachine.canCommitCache(saveCache: true, terminated: false, exitCode: 0))
        #expect(!BuilderMachine.canCommitCache(saveCache: true, terminated: true, exitCode: 1))
        #expect(!BuilderMachine.canCommitCache(saveCache: true, terminated: true, exitCode: nil))

        let reason = "buildkitd: got SIGTERM/SIGINT, forcing shutdown\n"
        #expect(BuilderMachine.canCommitCache(saveCache: true, terminated: true, exitCode: 1, reason: reason))
        #expect(
            !BuilderMachine.canCommitCache(saveCache: true, terminated: false, exitCode: 1, reason: reason)
        )
        #expect(
            !BuilderMachine.canCommitCache(
                saveCache: true,
                terminated: true,
                exitCode: 1,
                reason: reason + "buildkitd: failure"
            )
        )
        #expect(
            !BuilderMachine.canCommitCache(saveCache: true, terminated: true, exitCode: 137, reason: reason)
        )
    }


    @Test func idleBuilderIsReplacedOnlyAfterSessionRecovery() async throws {
        let old = Guest()
        let fresh = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) { await old.events.isEmpty ? old : fresh }
        try await builder.withConnection { _ in }
        try await builder.suspendNetwork()
        #expect(await old.events == [.start, .stop])
        #expect(await old.savedCache)
        try await expectRejection(builder, reason: "network recovery")
        #expect(await fresh.events.isEmpty)
        await builder.resumeNetwork()
        try await builder.withConnection { socket in #expect(socket == fresh.socket) }
        try await builder.shutdown()
        #expect(await fresh.events == [.start, .stop])
    }

    @Test func resetNeverCancelsAnActiveBuild() async throws {
        let vm = Guest()
        let entered = Signal()
        let release = Signal()
        let builder = BuilderVM(networks: FakeRuntime().networks) { vm }
        let work = Task {
            try await builder.withConnection { _ in
                entered.signal()
                await release.wait()
                try Task.checkCancellation()
            }
        }
        await entered.wait()
        await #expect(throws: Problem.self) { try await builder.suspendNetwork() }
        #expect(await vm.events == [.start])
        release.signal()
        try await work.value
        try await builder.shutdown()
    }

    @Test func successfulStopReplyStillRequiresBuilderAbsence() async throws {
        let vm = Guest(unconfirmed: true)
        let builder = BuilderVM(networks: FakeRuntime().networks) { vm }
        try await builder.withConnection { _ in }
        await #expect(throws: Problem.self) { try await builder.suspendNetwork() }
        #expect(await builder.ownsNetwork)
        try await expectRejection(builder, reason: "network recovery")
        #expect(await vm.events == [.start, .stop])
    }


    @Test func shutdownBeforeFirstUseNeverBoots() async throws {
        let builder = BuilderVM(networks: FakeRuntime().networks) {
            Issue.record("Unexpected boot")
            return Guest()
        }

        try await builder.shutdown()
        try await expectRejection(builder, reason: "shutting down")
    }

    @Test func reusesReadyMachineAfterRecipeFailure() async throws {
        let guest = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) { guest }

        await #expect(throws: Problem.self) {
            try await builder.withConnection { _ in throw Problem("bad Dockerfile") }
        }
        try await builder.withConnection { socket in
            #expect(socket == guest.socket)
        }

        try await builder.shutdown()
        try await builder.shutdown()
        #expect(await guest.events == [.start, .stop])
    }

    @Test func failedStartupIsCleanedUpBeforeRetry() async throws {
        let broken = Guest(failStart: true)
        let healthy = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) {
            await broken.events.isEmpty ? broken : healthy
        }

        await #expect(throws: Problem.self) {
            try await builder.withConnection { _ in Issue.record("Used an unready machine") }
        }
        #expect(await broken.events == [.start, .stop])
        #expect(await !broken.savedCache)

        try await builder.withConnection { socket in
            #expect(socket == healthy.socket)
        }
        try await builder.shutdown()
        #expect(await healthy.events == [.start, .stop])
        #expect(await healthy.savedCache)
    }


    @Test func startupCleanupMustSucceedBeforeAllocatingAgain() async throws {
        let first = Guest(failStart: true, failStop: true)
        let replacement = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) {
            if await first.events.isEmpty { return first }
            #expect(await first.events == [.start, .stop])
            return replacement
        }

        await #expect(throws: Problem.self) {
            try await builder.withConnection { _ in Issue.record("Used failed VM") }
        }
        try await builder.withConnection { socket in
            #expect(await !first.savedCache)
            #expect(socket == replacement.socket)
        }
        try await builder.shutdown()
    }


    @Test func unconfirmedStopNeverReusesOrRestartsTheGuest() async throws {
        let first = Guest(failStart: true, failStop: true, unconfirmed: true)
        let builder = BuilderVM(networks: FakeRuntime().networks) {
            #expect(await first.events.isEmpty)
            return first
        }

        await #expect(throws: Problem.self) {
            try await builder.withConnection { _ in Issue.record("Used failed VM") }
        }
        #expect(await builder.phase == .stopFailed)
        try await expectRejection(builder, reason: "Restart netcomposed")
        try await expectRejection(builder, reason: "Restart netcomposed")
        #expect(await first.events == [.start, .stop])
    }


    @Test func unexpectedExitRetainsNetworkUntilStopIsConfirmed() async throws {
        let guest = Guest(failStop: true, unconfirmed: true)
        let builder = BuilderVM(networks: FakeRuntime().networks) { guest }
        let build = Pause()
        var phases = [await builder.phase]
        #expect(await !builder.ownsNetwork)

        let request = Task { try await builder.withConnection { _ in await build.suspend() } }
        await build.entered.wait()
        phases.append(await builder.phase)
        #expect(await builder.ownsNetwork)

        guest.exit.signal()
        try await #require(throws: CancellationError.self) { try await request.value }
        phases.append(await builder.phase)
        #expect(await builder.ownsNetwork)

        try await #require(throws: Problem.self) { try await builder.shutdown() }
        phases.append(await builder.phase)
        #expect(await builder.ownsNetwork)
        #expect(await guest.events == [.start, .stop])

        #expect(phases == [.stopped, .running, .stopping, .stopFailed])
        #expect(Set(phases) == Set(BuilderVM.Machine.Kind.allCases))
    }


    @Test func shutdownDuringStartupNeverEntersBuild() async throws {
        let boot = Pause()
        let guest = Guest(boot: boot)
        let builder = BuilderVM(networks: FakeRuntime().networks) { guest }

        let request = Task {
            try await builder.withConnection { _ in Issue.record("Started after shutdown") }
        }
        await boot.entered.wait()
        try await expectRejection(builder, reason: "busy")

        try await builder.shutdown()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(await guest.events == [.start, .stop])
    }

    @Test func shutdownWaitsForBuildCancellation() async throws {
        let guest = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) { guest }
        let build = Pause()

        let request = Task {
            try await builder.withConnection { _ in
                await build.suspend()
                #expect(Task.isCancelled)
                #expect(await guest.events == [.start])
            }
        }
        await build.entered.wait()
        try await expectRejection(builder, reason: "busy")

        try await builder.shutdown()
        await #expect(throws: CancellationError.self) { try await request.value }
        try await expectRejection(builder, reason: "shutting down")
        #expect(await guest.events == [.start, .stop])
    }

    @Test func callerCancellationReleasesOnlyTheRequest() async throws {
        let guest = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) { guest }
        let build = Pause()
        let request = Task { try await builder.withConnection { _ in await build.suspend() } }
        await build.entered.wait()

        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
        try await builder.withConnection { _ in }
        #expect(await guest.events == [.start])
        try await builder.shutdown()
    }


    @Test(arguments: [false, true])
    func unexpectedExitRetiresOnceAndAllowsRecovery(cleanupFails: Bool) async throws {
        let input: Incident = cleanupFails ? .builderCleanupFailure : .builderRetirement
        try await RecordedScenario.incident(input).verify()
    }

    func runRetirement(cleanupFails: Bool, trace: inout RecordedTrace) async throws {
        let first = Guest(failStop: cleanupFails)
        let replacement = Guest()
        let builder = BuilderVM(networks: FakeRuntime().networks) {
            await first.events.isEmpty ? first : replacement
        }
        let build = Pause()

        let request = Task { try await builder.withConnection { _ in await build.suspend() } }
        await build.entered.wait()
        try await #require(builder.phase == .running)
        first.exit.signal()
        try await #require(throws: CancellationError.self) { try await request.value }

        try await #require(builder.phase == .stopping)
        if !cleanupFails {
            let deadline = ContinuousClock.now + .seconds(3)
            while await !first.isStopped && ContinuousClock.now < deadline { await Task.yield() }
            trace.check("ownership", expected: false, actual: await builder.ownsNetwork)
        }
        if cleanupFails {
            try await #require(throws: Problem.self) {
                try await builder.withConnection { _ in Issue.record("Ignored cleanup failure") }
            }
        }
        try await builder.withConnection { socket in
            try #require(await first.events == [.start, .stop])
            try #require(socket == replacement.socket)
        }
        try await builder.shutdown()
        try await #require(builder.phase == .stopped)
        trace.mark("shutdown")
        trace.check(
            "retired replacement",
            expected: true,
            actual: await replacement.events == [.start, .stop]
        )
    }


    @Test func shutdownCancelsImagePreparationBeforeStartingServices() async throws {
        struct SlowBuild: Builder {
            let entered = Signal()
            func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
                entered.signal()
                try await Task.sleep(for: .seconds(5))
                Issue.record("Image preparation was not cancelled")
            }
        }

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let builder = SlowBuild()
        let runtime = FakeRuntime()
        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: builder)
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let recipe = BuildRecipe(context: "/src", dockerfile: "/src/Dockerfile")
        let project = ProjectSpec(
            name: "demo",
            services: ["app": Spec(image: "app", command: ["start"])],
            sources: ["app": ImageSource(build: recipe)]
        )
        let request = Request(project: "demo", service: "", command: .up(project, selected: [], build: true))
        let operation = Task { await daemon.handle(request) }
        await builder.entered.wait()

        try await daemon.shutdown()
        let result = await operation.value
        #expect(result.code != 0)
        #expect(result.stderr.contains("cancelled"))
        #expect(await runtime.launches == 0)
        #expect(!FileManager.default.fileExists(atPath: home.path + "/projects/demo"))
    }


    private func expectRejection(_ builder: BuilderVM, reason: String) async throws {
        do {
            try await builder.withConnection { _ in Issue.record("Unexpected connection") }
        } catch let error as Problem {
            #expect(error.description.contains(reason))
        }
    }
}


private actor Guest: BuilderGuest {
    enum Event { case start, stop }
    private(set) var events: [Event] = []
    private(set) var savedCache = false

    let generation = UUID()
    let socket = URL(fileURLWithPath: "/unused/\(UUID())")
    let exit = Signal()

    private let boot: Pause?
    private let failStart: Bool
    private let failStop: Bool
    private(set) var isStopped = false
    private let unconfirmed: Bool

    init(boot: Pause? = nil, failStart: Bool = false, failStop: Bool = false, unconfirmed: Bool = false) {
        self.unconfirmed = unconfirmed
        self.boot = boot
        self.failStart = failStart
        self.failStop = failStop
    }

    func startAndCheckWorker() async throws {
        events.append(.start)
        await boot?.suspend()
        if failStart { throw Problem("worker unavailable") }
    }

    func wait() async throws -> Int32 {
        await exit.wait()
        return 0
    }

    func stop(saveCache: Bool) async throws {
        events.append(.stop)
        savedCache = saveCache
        exit.signal()
        isStopped = !unconfirmed
        if failStop {
            throw Problem("cleanup failed")
        }
    }
}


private struct Signal: Sendable {
    private let channel = AsyncStream<Void>.makeStream()

    func signal() { channel.continuation.finish() }

    func wait() async {
        for await _ in channel.stream {}
    }
}

private struct Pause: Sendable {
    let entered = Signal()

    func suspend() async {
        entered.signal()
        await Signal().wait()
    }
}
