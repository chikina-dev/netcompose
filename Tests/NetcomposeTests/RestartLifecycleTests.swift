import Domain
import Foundation
import TestSupport
import Testing

@testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = RestartVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery


struct RestartLifecycleTests {
    @Test func exploreEveryDeclaredEdge() throws {
        try Scope.verifyExploration(
            from: [.fresh],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: verify
        )
    }

    private func verify(_ step: Scope.Graph.Step) throws -> RestartLifecycle {
        let fixture = try HistoryFixture(step.state)
        let prior = fixture.prior
        var stored = prior

        switch (Scope.expected(step.state, step.input), step.state.decide(step.input)) {
        case (.allow, .allow):
            stored.cancel()
            guard prior == stored else { throw Problem("Cancellation was not idempotent") }
        case (.deny, .reject):
            do {
                try fixture.reject(step.input, using: &stored)
                throw UnexpectedPermission()
            } catch is Problem {
                guard prior == stored else { throw Problem("Rejection modified restart history") }
            }
        case (.write(let expected, let next), .perform(let effect)) where expected == effect:
            var probe = EffectProbe(effect, delivery: step.outcome)
            do {
                try probe.perform(effect) { stored = try fixture.applying(effect) }
                guard stored.phase == next else { throw Problem("Wrong restart destination") }
            } catch is EffectProbe<Effect>.Interrupted {}
            guard probe.reached else { throw Problem("Missing restart effect") }
            try fixture.verify(stored, after: effect, delivery: step.outcome)
        default: throw Problem("Unexpected restart permission")
        }
        return stored.phase
    }

    private struct UnexpectedPermission: Error {}


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func durableHistory(_ effect: Effect, _ delivery: Delivery) async throws {
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let startingPoints = RestartLifecycle.allCases.filter { state in
            RestartLifecycle.Input.allCases.contains { input in
                if case .write(let operation, _) = Scope.expected(state, input) { return operation == effect }
                return false
            }
        }
        try #require(!startingPoints.isEmpty)
        for state in startingPoints {
            try await interrupt(HistoryFixture(state), effect, delivery)
        }
        try trial.finish(.passed)
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }

    private func interrupt(_ fixture: HistoryFixture, _ effect: Effect, _ delivery: Delivery) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "worker")
        let runtime = FakeRuntime()
        let pending = try await files.prepare(
            runtime.resolve(Spec(image: "app", command: ["run"], restart: .always)),
            runtime: runtime
        )
        let record = try files.activatedFixture(pending)
        try files.db.update { rows in
            var saved = try #require(try rows.get(files.index))
            saved.launchGeneration = fixture.prior.dispatched ?? fixture.initial
            saved.history = fixture.prior
            if effect == .replaceAttempt { saved.restart = .dispatched(fixture.attempt) }
            try rows.recordRetryWindow(fixture.prior, for: record.id)
            try rows.put(files.index, saved)
        }
        let prior = fixture.prior
        let next = try fixture.applying(effect)

        let clock = ContinuousClock()
        let ticket = RestartTicket(container: record.id, exit: fixture.initial, deadline: clock.now)
        let input: LaunchInput?
        switch effect {
        case .consumeExit: input = try files.launchFixture(.retry(ticket))
        case .replaceAttempt: input = try files.launchFixture(.replacement(fixture.attempt))
        case .recordExit, .invalidate: input = nil
        }
        var deliveryOwner: LaunchDelivery?
        defer { withExtendedLifetime(deliveryOwner) {} }
        func write() throws {
            switch effect {
            case .consumeExit, .replaceAttempt:
                let reservation = try LaunchScope().reserve(
                    try #require(input),
                    attempt: try #require(next.dispatched),
                    clock: clock,
                    command: nil,
                    store: files
                )
                deliveryOwner = reservation.delivery
            case .recordExit:
                let exit = GuestExit(
                    generation: prior.dispatched ?? fixture.initial,
                    code: 7,
                    error: nil,
                    observedAt: fixture.at,
                    endedAt: clock.now
                )
                let change = ExitUpdate(container: record.id, exit: exit, prior: prior, suppressRetry: false)
                _ = try files.saveExit(change, replacing: prior)
            case .invalidate:
                try files.updateRestart(RestartEdit(target: record.id, prior: prior, change: .cancel))
            }
        }
        switch delivery {
        case .before:
            let trigger = try WriteInterruption(restartHistoryIn: home, service: record.service)
            let error = try #require(throws: Problem.self, performing: write)
            try #require(trigger.observed(error.description))
            try trigger.remove()
        case .success:
            try write()
        case .after:
            var probe = EffectProbe(effect, delivery: .after)
            try #require(throws: EffectProbe<Effect>.Interrupted.self) { try probe.perform(effect, write) }
            try #require(probe.applied)
        }

        let reopened = try ContainerFiles(home: home, project: "demo", service: record.service)
        let observed = try reopened.restartHistory(record.id)
        try fixture.verify(observed, after: effect, delivery: delivery)
        if delivery == .before { try write() }
        for _ in 0..<2 {
            try #require(throws: Problem.self, performing: write)
            try #require(try reopened.restartHistory(record.id) == next)
        }
    }
}


private struct HistoryFixture {
    let initial = UUID()
    let attempt = UUID()
    let replacement = UUID()
    let at = Date(timeIntervalSince1970: 1_700_000_000)
    let prior: RestartHistory

    init(_ state: RestartLifecycle) throws {
        var saved = RestartHistory()
        if state != .fresh { try saved.exited(initial, code: 1, at: at) }
        if state == .dispatched { try saved.dispatch(attempt, after: initial) }
        if state == .cancelled { saved.cancel() }
        prior = saved
    }

    func applying(_ effect: Effect) throws -> RestartHistory {
        var next = prior
        switch effect {
        case .recordExit: try next.exited(prior.dispatched ?? initial, code: 7, at: at)
        case .consumeExit: try next.dispatch(attempt, after: initial)
        case .replaceAttempt: try next.replaceDispatch(attempt, with: replacement)
        case .invalidate: next.cancel()
        }
        return next
    }

    func reject(_ input: RestartLifecycle.Input, using saved: inout RestartHistory) throws {
        switch input {
        case .exit: try saved.exited(initial, code: 7, at: at)
        case .dispatch: try saved.dispatch(attempt, after: initial)
        case .replace: try saved.replaceDispatch(attempt, with: replacement)
        case .stale: try saved.dispatch(attempt, after: UUID())
        case .cancel: saved.cancel()
        }
    }

    func verify(_ saved: RestartHistory, after effect: Effect, delivery: Delivery) throws {
        guard saved.phase == Scope.reopened(prior.phase, after: effect, delivery: delivery)
        else { throw Problem("Incorrect durable state") }
        if delivery == .before {
            guard saved == prior else { throw Problem("Unexpected write") }
            return
        }
        let expected = prior.attempts + (effect == .consumeExit ? 1 : 0)
        guard saved.attempts == expected else { throw Problem("Incorrect retry budget") }
        if effect != .recordExit, saved.lastExit != prior.lastExit { throw Problem("Lost exit evidence") }
        switch effect {
        case .recordExit:
            guard saved.unconsumed?.code == 7, saved.lastExit?.time == at,
                saved.lastExit?.generation == (prior.dispatched ?? initial)
            else { throw Problem("Wrong exit") }
        case .consumeExit, .replaceAttempt:
            guard saved.dispatched == (effect == .consumeExit ? attempt : replacement),
                saved.unconsumed == nil
            else { throw Problem("Wrong dispatch") }
        case .invalidate:
            guard saved.unconsumed == nil, saved.dispatched == prior.dispatched
            else { throw Problem("Cancelled exit reused") }
        }
    }
}
