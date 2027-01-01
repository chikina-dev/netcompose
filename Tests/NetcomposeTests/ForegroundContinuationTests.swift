import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Session
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private final class SurveyPause: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let arrived = DispatchSemaphore(value: 0)

    func waitForEntry() throws {
        guard arrived.wait(timeout: .now() + 5) == .success else {
            throw Problem("Foreground survey did not enter")
        }
    }

    func hold() {
        arrived.signal()
        if release.wait(timeout: .now() + 15) != .success {
            Issue.record("Foreground survey was never released")
        }
    }

    func resume() { release.signal() }
}

extension Controller {
    fileprivate func pauseForegroundRead(_ pause: SurveyPause) { pause.hold() }
}

/// Pause after the initial membership lookup, before the controller survey.
/// SQLite compares deadlines against Date(), so place a delayed survey's
/// start in the past and bring its clock up to the present before the write.
private final class ForegroundSurveyClock: LifecycleClock {
    let timer = ManualClock()
    private let survey = Mutex((armed: false, offset: TimeInterval.zero))
    let sample = SurveyPause()

    func arm(delayed: Bool) {
        survey.withLock { $0 = (true, delayed ? -31 : 0) }
    }

    var now: ContinuousClock.Instant { timer.now }
    var minimumResolution: Duration { timer.minimumResolution }
    var wallNow: Date {
        let captured = survey.withLock { value in
            defer { value.armed = false }
            return value
        }
        let date = timer.wallNow.addingTimeInterval(captured.offset)
        if captured.armed { sample.hold() }
        return date
    }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try await timer.sleep(until: deadline, tolerance: tolerance)
    }
}

extension LifecycleRegressionTests {
    enum ForegroundSurvey: String, CaseIterable { case normal, recovered, deadline }

    @Test(arguments: ForegroundSurvey.allCases)
    func foregroundContinuation(_ survey: ForegroundSurvey) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/continuity/foregroundContinuation/\(survey.rawValue)"
        ])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let clock = ForegroundSurveyClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = ProjectSpec(name: "demo", services: ["app": fixture.connected])
        let (output, selection) = await daemon.foregroundLaunch(
            fixture.request(.foregroundUp(spec, selected: [], build: false))
        )
        try #require(output.code == 0, "\(output.stderr)")
        let id = try #require(output.operationID)
        let logs = try #require(selection)
        let identities = try #require(output.identities)
        let member = try await logs.workspace.existing("app")
        let guest = try #require(await runtime.guests[fixture.owner])
        let files = try app
        let original = try #require(try files.load())
        let revision = try #require(try files.db.read { try $0.get(files.index)?.head?.revision })
        let before = try await runtime.networkService.perform(.inspect)
        try #require(before.bindings[fixture.owner] != nil)
        try #require(!original.manuallyStopped)
        let store = LocalStorage(home: home)
        let io = SessionIO { _, _ in }
        let session = try await daemon.beginStream(io, attached: true)
        let handoff = await daemon.observeAttachment(logs, identities: identities, io: io)
        let database = home.appendingPathComponent("metadata.db")
        let backup = home.appendingPathComponent("saved.db")
        if survey == .recovered {
            try manager.moveItem(at: database, to: backup)
            try manager.createDirectory(at: database, withIntermediateDirectories: false)
        }

        // The clock and the controller each pause a synchronous actor turn.
        // Keep both the controller blocker and the driver that releases them
        // off the cooperative worker needed by the attachment observer.
        try await withTaskExecutorPreference(DispatchSerialQueue(label: "test.foreground.driver")) {
            let surveyRead = SurveyPause()
            defer {
                clock.sample.resume()
                surveyRead.resume()
            }
            clock.arm(delayed: survey == .deadline)
            io.disconnect()
            try clock.sample.waitForEntry()
            let blocker = Task(executorPreference: DispatchSerialQueue(label: "test.foreground.blocker")) {
                await member.pauseForegroundRead(surveyRead)
            }
            try surveyRead.waitForEntry()
            clock.sample.resume()
            try await waitFor("disconnect registered before controller read") {
                await daemon.admission.blocksRetry(fixture.owner)
            }
            try #require(await guest.code == nil)
            switch survey {
            case .normal: break
            case .recovered:
                try #require(throws: (any Error).self) { try store.membership(project: "demo") }
                try manager.removeItem(at: database)
                try manager.moveItem(at: backup, to: database)
            case .deadline:
                clock.timer.advance(by: .seconds(31))
            }
            try #require(try files.load() == original)
            try #require(try store.unfinishedRequests() == [id])
            try #require(try files.interruptedStops().isEmpty)
            surveyRead.resume()
            await blocker.value
        }
        try await handoff.value
        await daemon.endStream(session, io: io)

        try #require(await guest.code == 0)
        try #require(await runtime.launchRequests == 1)
        try #require(await member.state == .stopped)
        let stopped = try #require(try files.load())
        try #require(stopped.id == original.id && stopped.manuallyStopped)
        try #require(try files.db.read { try $0.get(files.index)?.head?.revision } == revision + 1)
        try #require(try files.interruptedStops().isEmpty)
        let after = try await runtime.networkService.perform(.inspect)
        try #require(after.bindings[fixture.owner] == nil)
        try #require(try await daemon.finishForeground(output) == 0)
        try #require(try store.result(id)?.identities == identities)
        try #require(try store.unfinishedRequests().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
