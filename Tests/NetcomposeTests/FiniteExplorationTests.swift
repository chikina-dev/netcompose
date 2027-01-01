import Domain
import TestSupport
import Testing

struct FiniteExplorationTests {
    private enum State: CaseIterable { case closed, open, retired }
    private enum Input: CaseIterable { case change, inspect }
    private typealias Graph = FiniteExploration<State, Input, Bool>

    private func next(_ step: Graph.Step) -> State {
        guard step.input == .change, step.outcome else { return step.state }
        switch step.state {
        case .closed: return .open
        case .open: return .retired
        case .retired: return .retired
        }
    }

    @Test func checksLoopsAndRevisitsWithoutExpandingThemTwice() throws {
        let result = try Graph.run(
            from: [.closed],
            outcomes: { _, _ in [false, true] },
            verify: next
        )
        #expect(result.paths.count == State.allCases.count)
        #expect(result.edges.count == State.allCases.count * Input.allCases.count * 2)
        #expect(result.paths[.retired]?.map(\.state) == [.closed, .open])
    }

    @Test func omittingAnOutcomeOrAStateFailsClosed() throws {
        for missing in [true, false] {
            do {
                _ = try Graph.run(
                    from: [.closed],
                    outcomes: { _, _ in missing ? [] : [false] },
                    verify: next
                )
                Issue.record("Incomplete exploration accepted")
            } catch ExplorationFailure.unclassified {
                #expect(missing)
            } catch ExplorationFailure.unreached {
                #expect(!missing)
            }
        }
    }

    @Test func preservesTheShortestFailingPrefix() throws {
        do {
            _ = try Graph.run(
                from: [.closed],
                outcomes: { _, _ in [true] },
                verify: { step in
                    if step.state == .open, step.input == .inspect { throw Fault.broken }
                    return next(step)
                }
            )
            Issue.record("Skipped the failing self-loop")
        } catch ExplorationFailure.violation(let path, let reason) {
            #expect(path == ["closed + change [true]", "open + inspect [true]"])
            #expect(reason == "broken")
        }
    }

    private enum Fault: Error { case broken }

    @Test func injectionTargetsTheCorrectOccurrenceAndPreservesTheEffect() throws {
        var calls = 0
        var probe = EffectProbe(Input.change, delivery: .after, occurrence: 2)
        try probe.perform(.change) { calls += 1 }
        try probe.perform(.inspect) { calls += 1 }
        #expect(!probe.reached)
        #expect(throws: EffectProbe<Input>.Interrupted.self) {
            try probe.perform(.change) { calls += 1 }
        }
        #expect(probe.applied && calls == 3)
        try probe.perform(.change) { calls += 1 }
        #expect(calls == 4)
    }
}


extension FiniteExplorationTests {
    @Test func observationsDistinguishRejectionFromAnAllowedSelfLoop() throws {
        typealias Scope = LogVerificationScope
        let graph = try Scope.Graph.run(
            from: Array(LogRecovery.allCases),
            outcomes: { _, _ in [.success] },
            verify: { $0.state }
        )
        let observed = Scope.observed(in: graph) { _, _ in .allow }
        let missing = Set(Scope.explorationRules).subtracting(observed)
        #expect(missing.contains("node/storage.logs/transition/pending/read/deny->pending"))
        #expect(observed.contains("node/storage.logs/transition/pending/read/allow->pending"))
    }
}
