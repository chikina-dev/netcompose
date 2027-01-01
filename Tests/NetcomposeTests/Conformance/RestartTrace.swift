import Foundation
import Testing

// The first observation of a race is deliberately partial. A later read sees the full history.
struct RestartStopView: Codable { let manual, running: Bool }
enum RestartSample: Codable {
    case snapshot(RestartState.View)
    case stopResult(RestartStopView)
}

struct RestartMeasurement: Codable {
    let action: RestartState.Action
    let outcome: ModelDelivery
    let sample: RestartSample

    init(_ action: RestartState.Action, _ outcome: ModelDelivery = .ok, _ sample: RestartSample) {
        self.action = action
        self.outcome = outcome
        self.sample = sample
    }
}

struct RestartRun: Codable {
    let target: String?
    let initial: RestartState.View
    var steps = [RestartMeasurement]()
}

struct RestartCapture: Codable {
    let model: String
    let version: Int
    let runs: [RestartRun]
}

extension ModelGraph where N == RestartState {
    func verify(_ capture: RestartCapture) throws {
        guard capture.model == RestartState.model, capture.version == 3 else {
            throw ModelViolation.invalid("trace schema")
        }
        let planned = Dictionary(uniqueKeysWithValues: edges.map { ($0.key, path(to: $0)) })
        var seen = Set<String>()
        var faults = [String: Int]()
        var races = [0, 0]
        var concurrent = 0
        var narrowed = 0
        for run in capture.runs {
            let expected: [ModelEdge<RestartState>]?
            if let target = run.target {
                guard let path = planned[target], seen.insert(target).inserted else {
                    throw ModelViolation.invalid("trace ID")
                }
                expected = path
            } else {
                expected = nil
            }

            var states = try start("published", observed: run.initial)
            var path = [ModelEvent<RestartState>]()
            var awaitingRead = false
            var failed = false
            for m in run.steps {
                let input = ModelEvent<RestartState>(m.action, m.outcome)
                if awaitingRead {
                    guard m.action == .read, m.outcome == .ok else {
                        throw ModelViolation.invalid("missing audit read")
                    }
                } else {
                    path.append(input)
                }
                if failed { continue }
                switch m.sample {
                case .stopResult(let part):
                    guard m.action == .stopAndDeadline else {
                        throw ModelViolation.invalid("unexpected partial observation")
                    }
                    states = try step(states, input) {
                        $0.manual == part.manual && $0.running == part.running
                    }
                    guard states.count == 2 else { throw ModelViolation.invalid("incomplete race") }
                    awaitingRead = true
                    continue
                case .snapshot(let view):
                    guard m.action != .stopAndDeadline else {
                        throw ModelViolation.invalid("missing stop observation")
                    }
                    let permitted = try step(states, input) { _ in true }
                    let after = permitted.filter { $0.view == view }
                    if after.isEmpty {
                        let detail =
                            "\(path.map(\.label).joined(separator: " → ")) expected \(permitted.map(\.view)); got \(view)"
                        faults[detail, default: 0] += 1
                        failed = true
                        // Keep consuming the trace only to check the requested action list below.
                        break
                    }
                    states = after
                    if awaitingRead {
                        guard states.count == 1 else { throw ModelViolation.invalid("ambiguous after audit") }
                        narrowed += 1
                        if expected == nil {
                            guard races.indices.contains(view.tries) else {
                                throw ModelViolation.invalid("retry budget")
                            }
                            races[view.tries] += 1
                        }
                        awaitingRead = false
                    }
                }
            }
            guard !awaitingRead else { throw ModelViolation.invalid("truncated race") }
            if let expected {
                guard expected.map(\.input) == path else { throw ModelViolation.invalid("incomplete path") }
                guard let edge = expected.last else { throw ModelViolation.invalid("empty restart path") }
                let trial = try Evidence.Trial(edge.requirements())
                if !failed, !states.contains(edge.target) {
                    throw ModelViolation.invalid("selected interleaving missed")
                }
                try trial.finish(failed ? .failed : .passed)
            } else {
                guard path == [ModelEvent(.exit7), ModelEvent(.stopAndDeadline, .raced)] else {
                    throw ModelViolation.invalid("unexpected live scenario")
                }
                let rule = IndependentHistory.rule("Restart/concurrent/\(concurrent)")
                try Evidence.Trial([rule]).finish(failed ? .failed : .passed)
                concurrent += 1
            }
        }
        guard concurrent == 30, races.reduce(0, +) == concurrent else {
            throw ModelViolation.invalid("missing or unobserved concurrent restart")
        }
        guard seen.count == planned.count else { throw ModelViolation.invalid("missing case") }
        for key in faults.keys.sorted() { Issue.record("Restart mismatch in \(faults[key]!) paths: \(key)") }
        print(
            "Restart: \(seen.count) planned paths, \(faults.values.reduce(0,+)) mismatches, \(faults.count) distinct first failures"
        )
        print(
            "Races: \(narrowed) narrowed; concurrent runs: attempts=0 \(races[0]), attempts=1 \(races[1])"
        )
    }
}
