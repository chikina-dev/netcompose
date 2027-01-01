import Domain
import Foundation
import LocalAPI
import Session
import Synchronization
import TestModel
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

final class BlockedOutput: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let writing = Mutex(false)
    var started: Bool { writing.withLock { $0 } }

    func write(_ data: Data, _ stderr: Bool) throws {
        let first = writing.withLock { state in
            defer { state = true }
            return !state
        }
        guard first else { return }
        guard gate.wait(timeout: .now() + 15) == .success else { throw Problem("Writer timed out") }
    }

    func release() { gate.signal() }
}


@Suite(.serialized, .timeLimit(.minutes(1)))
struct StopHandoffTests {
    @Test(arguments: StopHandoffCase.allCases)
    func stopContract(_ scenario: StopHandoffCase) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        let test = LifecycleRegressionTests()
        defer { try? FileManager.default.removeItem(at: test.home) }

        switch scenario {
        case .disconnectFirst: try await test.disconnectBeforeShutdown()
        case .shutdownWhileQueued: try await test.transferQueuedStop()
        case .deadlineDuringStop: try await test.expireWhileStopping()
        case .expiredBeforeAcceptance: try await test.expireBeforeAcceptance()
        case .superseded, .liveGuest, .retryWrite, .retryConfirmation, .staleRejection, .failedInterruption:
            try await test.stopEvidence(scenario)
        }
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func stopExpiresDuringObservation(deliverAlarm: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/stopBeforeAdmission/alarm=\(deliverAlarm)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: deliverAlarm)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline, "db": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["db"]), to: daemon)
        let member = try await daemon.workspace("demo").existing("db")
        await member.markNetworkUnobserved()
        try #require(await member.needsNetworkObservation)
        let guest = try #require(await runtime.guests[fixture.owner])
        let store = LocalStorage(home: home)
        let prior = try store.admissionSnapshot(project: "demo")
        let request = fixture.request(.project(.stop, nil, []))
        let notices = AsyncStream<UUID>.makeStream()
        await peer.interrupt(.holdInspection)
        let stop = Task { await daemon.handle(request, registrations: notices.continuation) }
        defer { peer.resume.continuation.finish() }
        for await _ in peer.inspecting.stream {}
        try #require(await member.launches.resources.version(of: .networkSession) != nil)
        try #require(try store.unfinishedRequests().isEmpty)
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(30))
        if !deliverAlarm { peer.resume.continuation.finish() }
        let result = await stop.value
        try #require(result.code == 1 && result.operationID == nil)
        try #require(result.stderr.contains("Timed out waiting for admission"))
        peer.resume.continuation.finish()
        try await waitFor("expired stop released the project") { await daemon.homeAvailable }
        notices.continuation.finish()
        var ids = notices.stream.makeAsyncIterator()
        try #require(await ids.next() == nil)
        try #require(await guest.code == nil)
        try #require(try app.interruptedStops().isEmpty)
        try #require(try store.admissionSnapshot(project: "demo").revisions == prior.revisions)
        try #require(try store.unfinishedRequests().isEmpty)

        let expired = OperationRequest(
            id: UUID(),
            input: request,
            action: .stop,
            membership: prior.membership,
            targets: ["app"],
            expires: .distantPast
        )
        let files = try app
        let record = try #require(try files.load())
        try #require(throws: StopAdmissionExpired.self) {
            try files.recordStops([record], including: nil, request: expired)
        }
        try #require(try store.pendingRequest(expired.id) == nil)
        let live = try await daemon.workspace("demo").existing("app")
        try #require(await live.state == .running)
        try #require(live.availability.available(in: nil) == record.id)
        try #require(try await live.execute(["read"], mode: .detached) == 0)
        try #require(try store.admissionSnapshot(project: "demo").revisions == prior.revisions)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.up, .start])
    func stopInterruptsLaunchBeforeItsReply(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/interruptLaunch/\(action)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let up = Request.Command.project(.up, ["app": fixture.connected], [])
        if action == .start {
            try await send(up, to: daemon)
            try await send(.project(.stop, nil, []), to: daemon)
        }
        let files = try app
        let store = LocalStorage(home: home)
        await runtime.pauseNextReply()
        let launch = Task {
            await daemon.handle(fixture.request(action == .up ? up : .project(.start, nil, ["app"])))
        }
        let original: ContainerID
        let receipt: UUID
        do {
            try await runtime.waitForLaunch()
            original = try #require(try files.membership()?["app"].id)
            let notices = AsyncStream<UUID>.makeStream()
            let stop = Task {
                await daemon.handle(
                    fixture.request(.project(.stop, nil, ["app"])),
                    registrations: notices.continuation
                )
            }
            try await waitFor("durable stop before launch reply") {
                try store.unfinishedRequests().count == 2
            }
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(31))
            let response = await stop.value
            notices.continuation.finish()
            var ids = notices.stream.makeAsyncIterator()
            receipt = try #require(await ids.next())
            try #require(response.code == 2 && response.operationID == receipt)
            try #require(try store.pendingRequest(receipt)?.targets == ["app": original])
            if action == .up {
                let tx = try #require(try files.pendingOperation()?.change.id)
                try #require(try files.candidate(tx).decision == .withdrawing)
            } else {
                try #require(try files.interruptedStops() == [original])
            }
        } catch {
            await runtime.resumeLaunch()
            _ = await launch.value
            throw error
        }
        await runtime.resumeLaunch()
        let rejected = await launch.value
        try #require(rejected.code != 0)
        let rejectedID = try #require(rejected.operationID)
        try #require(try store.result(rejectedID)?.outcomes == ["app": .superseded])
        try await waitFor("stop result after late reply") {
            try store.result(receipt)?.outcomes == ["app": .achieved]
        }
        try #require(await daemon.observeResult(receipt).code == 0)
        if action == .start {
            try #require(try files.load()?.manuallyStopped == true)
            try await send(.project(.down, nil, []), to: daemon)
        }
        try #require(try files.load() == nil)
        try await send(up, to: daemon)
        let successor = try #require(try files.load())
        try #require(successor.id != original)
        _ = await daemon.review(.operation(receipt))
        try #require(await daemon.observeResult(receipt).code == 0)
        try #require(try await daemon.workspace("demo").existing("app").state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    fileprivate func disconnectBeforeShutdown() async throws {
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .unlessStopped)
        let writer = BlockedOutput()
        let io = SessionIO(write: writer.write)
        defer { writer.release() }

        let stream = try await foreground(spec, daemon: daemon, runtime: runtime, io: io)
        let guest = try #require(await runtime.current)
        try Data("output".utf8).write(to: app.directory.appendingPathComponent("stdout.log"))
        try await waitFor("foreground writer") { writer.started }

        io.disconnect()
        let shutdown = Task { try await daemon.shutdown() }
        try await waitFor("stop while writer is blocked") { await guest.code == 0 }
        try await waitFor("confirmed client stop") {
            try app.load()?.manuallyStopped == true && app.interruptedStops().isEmpty
        }
        writer.release()
        _ = await stream.value
        try await shutdown.value

        let after = FakeRuntime()
        let next = Daemon(home: home, runtime: after, catalog: await daemon.catalog, clock: ManualClock())
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await after.launchRequests == 0)
        try await next.shutdown()
    }

    fileprivate func transferQueuedStop() async throws {
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])

        await runtime.pauseNextLaunch()
        let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["b"]))) }
        try await runtime.waitForLaunch()
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, []))) }
        do {
            try await waitFor("independent stop before restart reply") { await guest.code == 0 }
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(31))
            let response = await stop.value
            try #require(response.code == 2)
            let id = try #require(response.operationID)
            let store = LocalStorage(home: home)
            try #require(try store.pendingRequest(id)?.targets.count == 2)
            try #require(await guest.code == 0)
            await daemon.beginShutdown()
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        _ = await restart.value
        try await daemon.shutdown()
        try #require(await guest.code == 0)
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try app.interruptedStops().isEmpty)
    }

    fileprivate func expireBeforeAcceptance() async throws {
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.current)
        let resource = Resource.project("demo")
        try #require(await daemon.enter(resource))

        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, []))) }
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(31))
        let result = await stop.value
        await daemon.leave(resource)

        try #require(result.code == 1)
        try #require(result.stderr.contains("Timed out waiting for admission"))
        try #require(await daemon.enter(resource))
        try #require(await guest.code == nil)
        try #require(try app.load()?.manuallyStopped == false)
        try #require(try app.interruptedStops().isEmpty)
        await daemon.leave(resource)
        try await daemon.shutdown()
    }

    fileprivate func expireWhileStopping() async throws {
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.current)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let retiring = Mutex(false)
        await guest.observeStop {
            retiring.withLock { $0 = true }
            guard gate.wait(timeout: .now() + 15) == .success else { throw Problem("Stop timed out") }
        }

        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, []))) }
        try await waitFor("VM stop") { retiring.withLock { $0 } }
        try await clock.waitForAlarm(in: .seconds(30))
        stop.cancel()
        clock.advance(by: .seconds(31))
        try #require(await stop.value.code == 2)
        try #require(try app.interruptedStops().count == 1)

        gate.signal()
        try await waitFor("VM confirmation") { try app.interruptedStops().isEmpty }
        try #require(await guest.code == 0)
        try await daemon.shutdown()
    }
}


extension LifecycleRegressionTests {
    fileprivate func stopEvidence(_ scenario: StopHandoffCase) async throws {
        let runtime = FakeRuntime()
        let file = try app
        let member = try Controller(files: file, runtime: runtime)
        try await member.apply(.up, spec: Spec(image: "app", command: ["run"]))
        let guest = try #require(await runtime.current)
        let record = try #require(try file.load())

        switch scenario {
        case .liveGuest:
            let request = try #require(await member.interruptRestart())
            let saved = try file.recordStops([record])
            await member.acknowledgeStop(request, persisted: saved)
            try #require(await member.obligations.contains(.confirmStop))
            try #require(try await member.stopCompletion() == nil)
            try #require(try file.interruptedStops() == [record.id])
            try await member.shutdown()

        case .superseded:
            try await member.apply(.stop)
            try file.recordStops([record])
            let old = try #require(try await member.stopCompletion())
            try file.recordStops([record])
            try #require(throws: Problem.self) { try file.confirmStop(old) }
            try #require(try file.interruptedStops() == [record.id])
            let current = try #require(try await member.stopCompletion())
            try #require(current.group != old.group)
            try file.confirmStop(current)

        case .failedInterruption:
            let request = try #require(await member.interruptRestart())
            await member.rejectStopWrite(request)
            try #require(await member.obligations == [.saveStop])
            try #require(await member.state == .stopping)
            try #require(await guest.code == nil)
            try await member.shutdown()

        case .staleRejection:
            let first = try #require(await member.interruptRestart())
            let latest = try #require(await member.interruptRestart())
            let saved = try file.recordStops([record])
            await member.acknowledgeStop(latest, persisted: saved)
            await member.rejectStopWrite(first)
            try #require(await member.obligations == [.confirmStop])
            try await member.shutdown()

        case .retryConfirmation:
            let input = try #require(
                RecoveryScenario.repeatedStops.first {
                    $0.primary.effect == .stopConfirmed && $0.primary.timing == .before
                }
            )
            let fault = try #require(try DatabaseFault(in: home, fault: input.primary))
            let failure = try await #require(throws: Problem.self) { try await member.apply(.stop) }
            try #require(fault.observed(failure.description))
            try fault.remove()
            try #require(await guest.code == 0)
            try #require(await member.obligations.contains(.confirmStop))
            let group = try #require(try await member.stopCompletion()).group
            let durable = try #require(try file.load())
            try #require(try file.pendingStop(for: durable) == group)

            let blockNewStop = try WriteInterruption(restartHistoryIn: home, service: "app")
            try await member.rearmPendingWork(for: record.id)
            try blockNewStop.remove()
            try #require(await !member.obligations.contains(.confirmStop))
            try await member.shutdown()

        case .retryWrite:
            let fault = try WriteInterruption(restartHistoryIn: home, service: "app")
            let failure = try await #require(throws: Problem.self) { try await member.apply(.stop) }
            try #require(fault.observed(failure.description))
            try fault.remove()
            try #require(await guest.code == 0)
            try await member.rearmPendingWork(for: ContainerID())
            try #require(await member.obligations.contains(.saveStop))
            try await member.rearmPendingWork(for: record.id)
            try #require(await !member.obligations.contains(.saveStop))
            try await member.shutdown()

        default: throw Problem("Unexpected stop evidence case")
        }
        try #require(await guest.code == 0)
        try #require(try file.load()?.manuallyStopped == true)
        try #require(try file.interruptedStops().isEmpty)
    }
}


extension LifecycleRegressionTests {
    @Test func expiredInterruptDoesNotCreateStopWork() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/expiredInterrupt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await workspace.existing("app")
        let original = try app.membership()
        let plan = OperationRequest(
            id: UUID(),
            input: fixture.request(.project(.stop, nil, ["app"])),
            action: .stop,
            membership: original,
            targets: ["app"],
            expires: .distantPast
        )
        try await #require(throws: StopAdmissionExpired.self) {
            try await workspace.interruptRestart(["app"], admitted: original, submission: plan)
        }
        try #require(await member.obligations.isEmpty)
        try #require(await member.state == .running)
        try #require(try app.interruptedStops().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
