import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import Synchronization
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

// Review findings are evaluated against the intended contract on every explicit run.
// Never invert an assertion to accept the current failure.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LifecycleRegressionTests {
    let fixture = RecoveryContractTests()
    var home: URL { fixture.home }
    var app: ContainerFiles { get throws { try ContainerFiles(home: home, project: "demo", service: "app") } }

    func waitFor(_ detail: String, _ ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !ready() {
            guard ContinuousClock.now < deadline else { throw Problem("Not observed: \(detail)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @discardableResult
    func send(_ command: Request.Command, to daemon: Daemon) async throws -> Output {
        let result = await daemon.handle(fixture.request(command))
        try #require(result.code == 0, "\(result.stderr)")
        return result
    }

    func startDuringSurvey(
        _ daemon: Daemon,
        peer: PausedSurvey,
        failing: Bool = false,
        whilePaused: () async throws -> Void
    ) async throws -> Output {
        await peer.pauseNextRead(failing: failing)
        let start = fixture.request(.project(.start, nil, ["app"]))
        let delayed = Task { await daemon.handle(start) }
        do {
            try await waitFor("network survey") { await peer.paused }
            try await whilePaused()
        } catch {
            await peer.resume()
            _ = await delayed.value
            throw error
        }
        return try await resumeRejected(delayed, peer: peer)
    }


    private func resumeRejected(_ delayed: Task<Output, Never>, peer: PausedSurvey) async throws -> Output {
        let metadata = try MetadataObserver(home: home)
        let original = try metadata.version()
        let deliveries = await peer.deliveries
        await peer.resume()
        let result = await delayed.value
        try #require(try metadata.version() == original, "Stale command wrote metadata")
        try #require(await peer.deliveries == deliveries, "Stale command issued a network operation")
        return result
    }


    @Test(arguments: [false, true])
    func staleStartPreservesReplacementRetry(surveyFails: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/admission/staleStartPreservesReplacementRetry/surveyFails=\(surveyFails)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let oldID = try #require(try app.load()?.id)

        let result = try await startDuringSurvey(daemon, peer: peer, failing: surveyFails) {
            try await send(.project(.down, nil, []), to: daemon)
            let replacement = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
            try await send(.project(.up, ["app": replacement], []), to: daemon)
            try #require(try app.load()?.id != oldID)
            let guest = try #require(await runtime.current)
            await guest.exit(7)
            try await clock.waitForAlarm(in: .milliseconds(100))
        }

        try #require(result.code != 0)
        let replacement = try await daemon.workspace("demo").existing("app")
        let stillScheduled = await replacement.hasRestartDeadline
        try #require(stillScheduled, "A rejected request cancelled the new owner's retry")
        if stillScheduled {
            clock.advance(by: .milliseconds(100))
            try await waitFor("replacement's retry") { await runtime.launchRequests == 3 }
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func startCannotLoseDependencyIdentity(recreate: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/admission/startCannotLoseDependencyIdentity/recreate=\(recreate)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        let dependent = Spec(
            image: fixture.image,
            command: ["run"],
            networks: fixture.connected.networks,
            dependsOn: ["db"]
        )
        let specs = ["app": dependent, "db": fixture.offline]
        try await send(.project(.up, specs, []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)

        let result = try await startDuringSurvey(daemon, peer: peer) {
            try await send(.project(.down, nil, ["db"]), to: daemon)
            if recreate { try await send(.project(.up, specs, ["db"]), to: daemon) }
        }
        try #require(result.code != 0, "The dependency was removed during preflight")
        try #require(await runtime.launchRequests == (recreate ? 3 : 2))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func expiredSurveyCannotStartRepair(failure: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/admission/expiredSurveyCannotStartRepair/failure=\(failure)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)

        let result = try await startDuringSurvey(daemon, peer: peer, failing: failure) {
            clock.advance(by: .seconds(30))
        }
        try #require(result.code != 0)
        try #require(await runtime.launchRequests == 1)
        try #require(try app.load()?.manuallyStopped == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func lateRepairCannotAdoptAnotherTransaction() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/lateRepairCannotAdoptAnotherTransaction"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)

        let change = NetworkChange(project: "demo", requests: [:])
        let result = try await startDuringSurvey(daemon, peer: peer, failing: true) {
            _ = try app.begin(change, deleting: [:], declaration: nil)
        }
        try #require(result.code != 0)
        try #require(try app.pendingOperation()?.change.id == change.id)
        try #require(await runtime.launchRequests == 1)
        try app.simulateCompletion(change.id)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func recoveryWaitUsesTheOriginalDeadline(expired: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/recoveryWait/expired=\(expired)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        await peer.pauseNextRead()
        let start = Task { await daemon.handle(fixture.request(.project(.start, nil, ["app"]))) }
        try await waitFor("survey before recovery") { await peer.paused }
        clock.advance(by: .seconds(22))
        try #require(await daemon.holdRecovery("demo"))
        await peer.resume()
        do {
            try await clock.waitForAlarm(in: .seconds(8))
            clock.advance(by: .seconds(expired ? 8 : 7))
        } catch {
            await daemon.finishRecovery()
            _ = await start.value
            throw error
        }
        await daemon.finishRecovery()
        let result = await start.value
        try #require((result.code == 0) == !expired)
        try #require(await runtime.launchRequests == (expired ? 1 : 2))
        try #require(try app.load()?.manuallyStopped == expired)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func queuedLaunchExpiresWithoutReleasingTheHolder() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/admission/queuedLaunchExpiresWithoutReleasingTheHolder"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try #require(await daemon.enter(.images))
        let launch = Task {
            await daemon.handle(fixture.request(.project(.up, ["app": fixture.offline], [])))
        }
        try await waitFor("queued declaration") { await daemon.isBusy(.project("demo")) }
        clock.advance(by: .seconds(30))
        do {
            try await waitFor("expired declaration") { await !daemon.isBusy(.project("demo")) }
            try #require(await daemon.isBusy(.images))
        } catch {
            await daemon.leave(.images)
            _ = await launch.value
            throw error
        }
        await daemon.leave(.images)
        let result = await launch.value
        try #require(result.code != 0)
        try #require(await runtime.launchRequests == 0)
        try #require(try app.membership() == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    func foreground(
        _ spec: Spec,
        daemon: Daemon,
        runtime: FakeRuntime,
        io: SessionIO
    ) async throws -> Task<Int32, Never> {
        let definition = ProjectSpec(name: "demo", services: ["app": spec])
        try await send(.project(.up, definition.services, []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let directory = try app.directory
        for file in ["stdout.log", "stderr.log"] {
            try Data().write(to: directory.appendingPathComponent(file))
        }

        let request = fixture.request(.foregroundUp(definition, selected: [], build: false))
        let stream = Task { await daemon.endpoint.streams.stream(request, io: io) }
        try await waitFor("foreground publication") {
            guard await runtime.launchRequests == 2 else { return false }
            return await !daemon.isBusy(.project("demo"))
        }
        return stream
    }

    @Test(arguments: [false, true])
    func foregroundStopRevokesEarlierLaunch(writerFailure: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/admission/foregroundStopRevokesEarlierLaunch/writerFailure=\(writerFailure)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PausedSurvey()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        let marker = Data("interrupt foreground\n".utf8)
        let io = SessionIO { bytes, _ in
            if bytes == marker { throw POSIXError(.EPIPE) }
        }
        defer { io.disconnect() }
        let spec = fixture.connected
        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        await peer.pauseNextRead()
        let request = fixture.request(
            .up(ProjectSpec(name: "demo", services: ["app": spec]), selected: ["app"], build: false)
        )
        let delayed = Task { await daemon.handle(request) }

        do {
            try await waitFor("detached up in survey") { await peer.paused }
            if writerFailure {
                let output = try FileHandle(forWritingTo: app.directory.appendingPathComponent("stdout.log"))
                try output.seekToEnd()
                try output.write(contentsOf: marker)
                try output.close()
            } else {
                io.disconnect()
            }
            try await waitFor("foreground stop") {
                try await daemon.workspace("demo").existing("app").state == .stopped
            }
            _ = await stream.value
        } catch {
            io.disconnect()
            await peer.resume()
            throw error
        }

        let result = try await resumeRejected(delayed, peer: peer)
        try #require(result.code != 0, "The detached request survived foreground termination")
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func foregroundTracksExitUntilRetryIsResolved() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/foreground waits for save"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let io = SessionIO { _, _ in }
        defer { io.disconnect() }
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        let returned = Mutex<Int32?>(nil)
        let observer = Task {
            let result = await stream.value
            returned.withLock { $0 = result }
        }
        let c = try await daemon.workspace("demo").existing("app")
        let fault = try WriteInterruption(restartHistoryIn: home, service: "app")
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await waitFor("blocked exit write") { await fault.observed(c.failure ?? "") && clock.pending > 0 }
        let follows = await c.status.followsLogs
        try #require(follows, "The failed write still owns an unconsumed exit")
        // LogSession polls on wall time. Hold the retry clock still for three polls.
        try await Task.sleep(for: .milliseconds(350))
        let early = returned.withLock { $0 }
        try fault.remove()
        clock.advance(by: .milliseconds(100))
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitFor("automatic launch") { await runtime.launchRequests == 3 }
        try #require(early == nil, "Foreground returned before the automatic launch")
        io.disconnect()
        await observer.value
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension Daemon {
    fileprivate func holdRecovery(_ project: String) -> Bool {
        admission.beginRecovery(.projects([project]))
    }
}


private actor RetryInspection: NetworkService {
    private let manager = FakeRuntime().networks
    private var armed = false
    private var gate: CheckedContinuation<Void, Never>?

    func pause() { armed = true }
    var waiting: Bool { gate != nil }
    func resume() {
        gate?.resume()
        gate = nil
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        try await manager.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .inspect = command, armed {
            armed = false
            await withCheckedContinuation { gate = $0 }
        }
        return try await manager.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func foregroundWaitsForRetryPreparation(disconnect: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/foreground/preparing/disconnect=\(disconnect)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetryInspection()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        let result = Mutex<Int32?>(nil)
        let output = Mutex(Data())
        let io = SessionIO { data, _ in output.withLock { $0.append(data) } }
        defer { io.disconnect() }
        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        let completion = Task {
            let code = await stream.value
            result.withLock { $0 = code }
        }
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        try await waitFor("foreground reply") { output.withLock { !$0.isEmpty } }
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await peer.pause()
        clock.advance(by: .milliseconds(100))
        do {
            try await waitFor("retry inspection") { await peer.waiting }
            try #require(await !member.hasRestartDeadline)
            let ready = try await LogSource.canFinishFollowing([LogSource(controller: member)])
            try #require(!ready)
            // The API must remain attached across multiple log polling intervals.
            try await Task.sleep(for: .milliseconds(350))
            try #require(result.withLock { $0 } == nil)
            if disconnect {
                io.disconnect()
                try await waitFor("foreground stop intent") { try app.load()?.manuallyStopped == true }
            }
        } catch {
            await peer.resume()
            throw error
        }
        await peer.resume()

        let tail = Data("final output\n".utf8)
        if !disconnect {
            try await waitFor("replacement publication") { await member.state == .running }
            let replacement = try #require(await runtime.current)
            try #require(replacement !== guest)
            let handle = try FileHandle(forWritingTo: app.directory.appendingPathComponent("stdout.log"))
            try handle.seekToEnd()
            try handle.write(contentsOf: tail)
            try handle.close()
            await replacement.exit(0)
        }
        try await waitFor("foreground completion") { result.withLock { $0 != nil } }
        await completion.value
        if !disconnect {
            try #require(result.withLock { $0 } == 0)
            try #require(output.withLock { $0.suffix(tail.count) == tail })
        }
        clock.advance(by: .seconds(60))
        try await Controller.withMutations([member]) { _ in }
        try #require(await runtime.launchRequests == (disconnect ? 2 : 3))
        try #require(try app.load()?.manuallyStopped == disconnect)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
