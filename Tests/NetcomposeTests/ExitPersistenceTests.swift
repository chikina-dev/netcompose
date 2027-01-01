import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.timeLimit(.minutes(1)))
struct ExitPersistenceTests {
    private let fixture = RecoveryContractTests()
    private let clock = ManualClock()
    private let runtime = FakeRuntime()
    private var home: URL { fixture.home }
    private var files: ContainerFiles {
        get throws { try ContainerFiles(home: home, project: "demo", service: "app") }
    }

    private func launch() async throws -> Daemon {
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(2))
        let result = await daemon.handle(fixture.request(.project(.up, ["app": spec], [])))
        try #require(result.code == 0, "\(result.stderr)")
        return daemon
    }

    private func failExit(
        _ daemon: Daemon,
        at timing: RecoveryScenario.Timing
    ) async throws -> WriteInterruption {
        let controller = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let fault = try WriteInterruption(exitIn: home, service: "app", timing: timing)
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        try #require(await fault.observed(controller.failure ?? ""))
        return fault
    }


    @Test(arguments: RecoveryScenario.Timing.allCases, [false, true])
    func shutdownFlushesObservedExit(_ timing: RecoveryScenario.Timing, stop: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/shutdown/\(timing)/stop=\(stop)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let record = try #require(try files.load())
        let controller = try await daemon.workspace("demo").existing("app")
        let generation = try #require(await controller.interfaceSnapshot?.0)
        let fault = try await failExit(daemon, at: timing)
        try fault.remove()
        if stop {
            let result = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
            try #require(result.code == 0, "\(result.stderr)")
        }
        try await daemon.shutdown()
        let saved = try files.restartHistory(record.id)
        try #require(saved.lastExit?.generation == generation)
        try #require(saved.lastExit?.code == 7)
        try #require(saved.unconsumed == nil)
        try #require(try files.load()?.manuallyStopped == stop)
        try #require(await runtime.launchRequests == 1)
        try trial.finish(.passed)
    }

    @Test func obligationUnsavedExitBlocksCompletion() async throws {
        let trial = try Evidence.Trial(["boundary/executed/obligation/exit pending"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let fault = try await failExit(daemon, at: .before)
        let health = await daemon.handle(fixture.request(.health))
        try #require(health.stdout.contains("save guest exit"))
        try #require(await daemon.reconcile(.project("demo")).code != 0)
        try fault.remove()
        clock.advance(by: .milliseconds(100))
        try await clock.waitForAlarm(in: .milliseconds(100))
        let saved = await daemon.handle(fixture.request(.health))
        try #require(!saved.stdout.contains("save guest exit"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func failedShutdownLeavesReplayableExit() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/replay after rollback"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let record = try #require(try files.load())
        let fault = try await failExit(daemon, at: .before)
        await #expect(throws: (any Error).self) { try await daemon.shutdown() }
        try fault.remove()
        try #require(try ContainerFiles.unfinishedProjects(in: home).contains("demo"))
        let interrupted = try WriteInterruption(exitHandoffIn: home, replay: true)
        let failure = try #require(throws: Problem.self) {
            try StartupCleanup.discover(in: home, project: "demo")
        }
        try #require(interrupted.observed(failure.description))
        try interrupted.remove()
        try #require(try files.restartHistory(record.id).lastExit == nil)
        try #require(try ContainerFiles.unfinishedProjects(in: home).contains("demo"))
        for _ in 0..<2 {
            try StartupCleanup.run(in: home)
            let history = try files.restartHistory(record.id)
            try #require(history.lastExit?.code == 7)
            try #require(history.unconsumed == nil)
            try #require(try !ContainerFiles.unfinishedProjects(in: home).contains("demo"))
        }
        try trial.finish(.passed)
    }


    @Test func interruptedExitReplayIsScopedToItsOwner() async throws {
        let trial = try Evidence.Trial(["boundary/executed/handoff/partition/pending exit"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always)
        let other = await daemon.handle(fixture.request(.project(.up, ["worker": worker], ["worker"])))
        try #require(other.code == 0)
        let record = try #require(try files.load())
        let guest = try #require(await runtime.guests[fixture.owner])
        let fault = try WriteInterruption(exitIn: home, service: "app", timing: .before)
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await #expect(throws: (any Error).self) { try await daemon.shutdown() }
        try fault.remove()

        let interrupted = try WriteInterruption(exitHandoffIn: home, replay: true)
        let fresh = FakeRuntime()
        let next = Daemon(home: home, runtime: fresh, catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.isolated["demo"] != nil)
        try #require(await fresh.launchRequests == 1)
        try #require(try await next.workspace("demo").existing("worker").state == .running)
        try #require(try files.restartHistory(record.id).lastExit == nil)
        try interrupted.remove()

        let start = await next.handle(fixture.request(.project(.start, nil, ["app"])))
        try #require(start.code == 0, "\(start.stderr)")
        try #require(await next.isolated["demo"] == nil)
        try #require(await fresh.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func failedHandoffCannotReportCleanShutdown() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/failed handoff"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let fault = try await failExit(daemon, at: .before)
        let second = try WriteInterruption(exitHandoffIn: home, replay: false)
        let failure = try await #require(throws: Problem.self) { try await daemon.shutdown() }
        try #require(fault.observed(failure.description))
        try #require(second.observed(failure.description))
        try second.remove()
        try fault.remove()
        try #require(try files.db.read { try $0.keys("pending-exits").isEmpty })
        let member = try await daemon.workspace("demo").existing("app")
        try await member.shutdown()
        let owner = try #require(try files.load())
        try #require(try files.restartHistory(owner.id).lastExit?.code == 7)
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func stopAndExitWriteCommute(stopFirst: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/stopFirst=\(stopFirst)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let owner = try #require(try files.load())
        let member = try await daemon.workspace("demo").existing("app")
        let generation = try #require(await member.interfaceSnapshot?.0)
        let fault = try await failExit(daemon, at: .after)
        try fault.remove()

        func stop() async throws {
            let result = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
            try #require(result.code == 0, "\(result.stderr)")
        }
        if stopFirst { try await stop() }
        clock.advance(by: .milliseconds(100))
        let limit = ContinuousClock.now + .seconds(5)
        while try files.restartHistory(owner.id).lastExit == nil {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        if !stopFirst { try await stop() }
        clock.advance(by: .seconds(40))
        try await Controller.withMutations([member]) { _ in }
        let history = try files.restartHistory(owner.id)
        try #require(history.lastExit?.generation == generation)
        try #require(history.lastExit?.code == 7)
        try #require(history.attempts == 0 && history.unconsumed == nil)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(await !member.status.restartPending)
        try await daemon.shutdown()
        try #require(await runtime.launchRequests == 1)
        try trial.finish(.passed)
    }


    @Test func earlierVMExitCannotReplaceTheNextAttempt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/stale generation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let owner = try #require(try files.load())
        let member = try await daemon.workspace("demo").existing("app")
        let first = try #require(await member.interfaceSnapshot?.0)
        let prior = try files.restartHistory(owner.id)
        let stale = ExitUpdate(
            container: owner.id,
            exit: GuestExit(generation: first, code: 9, error: nil, observedAt: Date(), endedAt: clock.now),
            prior: prior,
            suppressRetry: true
        )
        try await member.apply(.stop)
        try await member.apply(.start)
        try #require(await member.interfaceSnapshot?.0 != first)
        try #require(try files.restartHistory(owner.id) == prior)
        try #require(throws: Problem.self) { try files.saveExit(ObservedExit(update: stale)) }
        try #require(throws: Problem.self) { try files.handoffExit(ObservedExit(update: stale)) }
        try #require(try files.restartHistory(owner.id) == prior)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func confirmingTheSameCommitCannotEraseARetriedExit() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/confirmed before retry"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(runtime, clock: clock)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": fixture.offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let member = try await workspace.existing("app")
        let record = try #require(try files.load())
        let request = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: ["app": record.id]
        )
        let gate = BatchPublication(transaction: request.id)
        let change = try Change(.start, current: await member.observe())
        let work = try await member.stageLaunch(change, gate: LaunchPublication(gate))
        try await files.commitStaged(request.id, started: work, leases: [:])
        await gate.holdUndecided(work, started: work)
        let vm = try #require(await runtime.current)
        await vm.exit(7)
        let limit = ContinuousClock.now + .seconds(5)
        while await member.state != .exited {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }

        let fault = try WriteInterruption(exitIn: home, service: "app", timing: .before)
        let failure = try await #require(throws: Problem.self) {
            try await member.settleActivation(request.id, committed: true)
        }
        try #require(fault.observed(failure.description))
        try fault.remove()
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let savedBy = ContinuousClock.now + .seconds(5)
        while try files.restartHistory(record.id).lastExit == nil {
            try #require(ContinuousClock.now < savedBy)
            await Task.yield()
        }
        let observed = try await runtime.networks.perform(.inspect)
        try await workspace.reconcile(observed, operations: files.pendingOperations())
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.restartHistory(record.id).lastExit?.code == 7)
        try #require(await member.status.state == .exited)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func stopReceiptCarriesAnExitQueuedBehindTheController(shutdown: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/queued receipt/shutdown=\(shutdown)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await launch()
        let record = try #require(try files.load())
        let member = try await daemon.workspace("demo").existing("app")
        let generation = try #require(await member.interfaceSnapshot?.0)
        let guest = try #require(await runtime.current)
        let (retiring, signal) = AsyncStream<Void>.makeStream()
        await guest.observeStop { signal.finish() }

        let closing = try await Controller.withMutations([member]) { slots -> Task<Void, Error>? in
            let closing = shutdown ? Task { try await member.shutdown() } : nil
            if shutdown {
                let deadline = ContinuousClock.now + .seconds(5)
                while await member.state != .stopping {
                    try #require(ContinuousClock.now < deadline)
                    await Task.yield()
                }
            }
            await guest.exit(7)
            for await _ in retiring {}
            if !shutdown {
                let stopped = Result {
                    try StopSelection([(member, record)], in: member.launches, including: nil, request: nil)
                        .submit(
                            to: member
                        )
                }
                try await member.completeStop(stopped, using: slots.permit(for: member))
            }
            return closing
        }
        try await closing?.value
        try await daemon.shutdown()
        let history = try files.restartHistory(record.id)
        try #require(history.lastExit?.generation == generation)
        try #require(history.lastExit?.code == 7)
        try #require(history.unconsumed == nil)
        try #require(try files.load()?.manuallyStopped == !shutdown)
        try #require(await runtime.launchRequests == 1)
        try trial.finish(.passed)
    }
}
