import Foundation
import TestModel
import Testing

extension ModelGraph where N == CommitState {
    func fixtures() -> [(ModelEdge<CommitState>, CommitScenario)] {
        edges.map { edge in
            var steps = [CommitState.launch] + path(to: edge).map(\.action)
            if !edge.target.confirmed { steps.append(.confirm) }
            if [.armed, .cancelled].contains(edge.target.timer) { steps.append(.deliverDeadline) }
            return (
                edge,
                CommitScenario(fault: edge.source.fault, foreground: edge.source.foreground, path: steps)
            )
        }
    }

    func replayCommit() async throws {
        let rows = fixtures()
        func observe(_ input: CommitScenario) async throws -> Int {
            let trace = try await RecoveryContractTests().run(input)
            let context = "joint/\(input.fault.rawValue)/foreground=\(input.foreground)"
            guard input.steps == trace.history.map(\.step) else {
                throw ModelViolation.invalid("CommitState steps")
            }
            var states = Set<CommitState>()
            for (i, o) in trace.history.enumerated() {
                guard let armed = o.retryArmed, let published = o.published else {
                    throw ModelViolation.invalid("incomplete sample")
                }
                let sample = CommitState.View(
                    launches: o.launches,
                    pending: o.pending,
                    applied: o.applied,
                    attached: o.attached,
                    stopped: o.stopped,
                    retryArmed: armed,
                    published: published
                )
                states =
                    try i == 0
                    ? start(context, observed: sample)
                    : step(states, ModelEvent(o.step)) { $0 == sample }
            }
            guard trace.complete else { throw ModelViolation.invalid(trace.summary) }
            return trace.history.count
        }
        var samples = 0
        for (edge, input) in rows {
            let trial = try Evidence.Trial(edge.requirements())
            samples += try await observe(input)
            try trial.finish(.passed)
        }
        print("Commit: \(edges.count) paths, \(samples) observations")
        var extra = 0
        for (position, input) in CommitScenario.required.enumerated() {
            let trial = try Evidence.Trial([IndependentHistory.rule("Commit/fixed/\(position)")])
            extra += try await observe(input)
            try trial.finish(.passed)
        }
        for seed in UInt64(0)..<128 {
            let trial = try Evidence.Trial([IndependentHistory.rule("Commit/seed/\(seed)")])
            extra += try await observe(CommitScenario.generate(seed: seed))
            try trial.finish(.passed)
        }
        print("Swift to TLC: \(CommitScenario.required.count) fixed + 128 seeds, \(extra) observations")
    }
}

extension ModelConformance {
    @Test func commit() async throws {
        let graph = try ModelGraph<CommitState>.load(from: directory)
        try await graph.replayCommit()
    }
}
