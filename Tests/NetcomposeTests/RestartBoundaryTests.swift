import Domain
import Foundation
import LocalAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.serialized, .timeLimit(.minutes(1)))
struct RestartBoundaryTests {
    @Test(arguments: RestartBoundary.allCases)
    func restartContract(_ scenario: RestartBoundary) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        switch scenario {
        case .savedFailure, .cleanExit, .unknownStatus, .exhausted, .foreignExit, .consumed, .interruptedStop,
            .cancelled:
            try restoredDispatch(scenario)
        case .lostNotice, .duplicateNotice, .failedWrite, .isolated, .sameDeadline, .obsoleteOwner:
            try await LifecycleRegressionTests().deliverRestart(scenario)
        }
        try trial.finish(.passed)
    }

    private func restoredDispatch(_ scenario: RestartBoundary) throws {
        let spec = Spec(image: "app", command: ["run"], restart: .onFailure(1))
        let record = Record(
            id: ContainerID(),
            service: "app",
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: nil
        )
        let stopped = Observation(
            owner: Owner(project: "demo", service: "app"),
            state: .stopped,
            prior: record,
            exit: nil,
            published: nil,
            hasGuest: false,
            links: nil,
            removing: false
        )
        let attempt = UUID()
        var history = RestartHistory()

        if scenario == .consumed || scenario == .exhausted {
            let earlier = UUID()
            try history.exited(earlier, code: 1, at: Date())
            try history.dispatch(attempt, after: earlier)
        }
        if scenario != .consumed {
            let generation = scenario == .foreignExit ? UUID() : attempt
            let code: Int32? = scenario == .unknownStatus ? nil : (scenario == .cleanExit ? 0 : 1)
            try history.exited(generation, code: code, at: Date())
        }
        if scenario == .cancelled { history.cancel() }

        func plan() throws -> RecoveryPlanner.Restoration {
            try RecoveryPlanner.restoration(
                stopped,
                restart: .dispatched(attempt),
                afterDaemonRestart: true,
                interrupted: scenario == .interruptedStop ? [record.id] : [],
                history: history,
                awaitingDecision: false,
                stop: .none
            )
        }
        switch scenario {
        case .savedFailure:
            try #require(try plan() == RecoveryPlanner.Restoration(.retry(attempt), resolving: attempt))
        case .foreignExit:
            try #require(throws: Problem.self) { try plan() }
        case .interruptedStop:
            try #require(try plan() == RecoveryPlanner.Restoration(.keep))
        case .cleanExit, .unknownStatus, .exhausted, .consumed, .cancelled:
            try #require(try plan() == RecoveryPlanner.Restoration(.keep, resolving: attempt))
        default: throw Problem("Unexpected restoration scenario")
        }
    }
}


extension LifecycleRegressionTests {
    fileprivate func deliverRestart(_ scenario: RestartBoundary) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        await daemon.startReconciliation()
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let specs = scenario == .sameDeadline ? ["app": spec, "b": spec] : ["app": spec]
        try await send(.project(.up, specs, []), to: daemon)

        let member = try await daemon.workspace("demo").existing("app")
        let id = try #require(try app.load()?.id)
        let target = ReconciliationTarget.container(fixture.owner, id)
        let guest = try #require(await runtime.guests[fixture.owner])
        let delay = Duration.milliseconds(100)
        let fault =
            scenario == .failedWrite
            ? try WriteInterruption(exitIn: home, service: "app", timing: .before) : nil
        await guest.exit(7)
        try await clock.waitForAlarm(in: delay)
        try #require(await daemon.discoverWork(.memory).contains(target))

        switch scenario {
        case .lostNotice:
            let scheduler = try #require(await daemon.reviews)
            await scheduler.replace(target, at: nil)
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(1))
            try #require(await runtime.launchRequests == 1)
            try #require(try app.restartHistory(id).attempts == 0)
            clock.advance(by: .seconds(29))

        case .duplicateNotice:
            // A scan and a normal notification both become due in this tick.
            clock.advance(by: .seconds(30))

        case .failedWrite:
            let fault = try #require(fault)
            try #require(await fault.observed(member.failure ?? ""))
            clock.advance(by: delay)
            try await clock.waitForAlarm(in: .milliseconds(200))
            try #require(try app.restartHistory(id).lastExit == nil)
            try #require(await member.obligations.contains(.saveExit))
            try fault.remove()
            clock.advance(by: .milliseconds(200))
            try await clock.waitForAlarm(in: delay)
            try #require(try app.restartHistory(id).unconsumed?.code == 7)
            try #require(await !member.obligations.contains(.saveExit))
            try #require(await runtime.launchRequests == 1)
            clock.advance(by: delay)

        case .isolated:
            let scope = await daemon.launches
            scope.isolation["demo"] = .shared(Problem("Metadata unavailable"))
            clock.advance(by: delay)
            try await clock.waitForAlarm(in: delay)
            try #require(await runtime.launchRequests == 1)
            try #require(try app.restartHistory(id).attempts == 0)
            try #require(try app.restartHistory(id).unconsumed?.code == 7)
            scope.isolation["demo"] = nil
            clock.advance(by: delay)

        case .sameDeadline:
            let other = Owner(project: "demo", service: "b")
            let sibling = try #require(await runtime.guests[other])
            let b = try await daemon.workspace("demo").existing("b")
            await sibling.exit(7)
            try await waitFor("two owners at one deadline") { await b.restartDeadline == clock.now + delay }
            try await waitFor("one shared sleep") { clock.pending == 1 }
            try await send(.project(.stop, nil, ["b"]), to: daemon)
            clock.advance(by: delay)

        case .obsoleteOwner:
            let scheduler = try #require(await daemon.reviews)
            await scheduler.replace(target, at: nil)
            clock.advance(by: delay)
            _ = await daemon.review(.container(fixture.owner, ContainerID()))
            try #require(await runtime.launchRequests == 1)
            try #require(try app.restartHistory(id).attempts == 0)
            _ = await daemon.review(target)

        default: throw Problem("Unexpected restart schedule")
        }

        try await waitFor("retry published") { await member.state == .running }
        let history = try app.restartHistory(id)
        try #require(history.attempts == 1 && history.dispatched != nil && history.unconsumed == nil)
        _ = await daemon.review(target)
        try #require(try app.restartHistory(id) == history)
        try #require(await runtime.launchRequests == specs.count + 1)
        try await daemon.shutdown()
        try #require(clock.pending == 0)
    }
}
