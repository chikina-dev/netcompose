import Foundation
import TestModel
import Testing

struct ObligationRun: Codable {
    typealias Action = ObligationNode.Action

    struct Step: Codable {
        let action: Action
        var observation: ObligationNode
    }

    let edge: String?
    let initial: ObligationNode
    var steps = [Step]()
    var actions: [Action] { steps.map(\.action) }
    var current: ObligationNode { steps.last?.observation ?? initial }

    /// At each observed prefix, queue the other possible experiments.
    /// The generator receives no graph, expected state or list of TLC paths.
    static func execute(
        _ prefix: [Action],
        targeting edge: String? = nil,
        alternatives: inout [[Action]]
    ) async throws -> Self {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        var fixture = try await ObligationFixture(home: home)
        var run = try await Self(edge: edge, initial: fixture.observe())
        while true {
            let action: Action
            if run.steps.count < prefix.count {
                action = prefix[run.steps.count]
            } else {
                guard edge == nil, let next = run.current.experiments.first else { break }
                for other in run.current.experiments.dropFirst() {
                    alternatives.append(run.actions + [other])
                }
                action = next
            }
            guard run.steps.count < 16 else { throw ModelViolation.invalid("I4: unbounded release history") }
            do {
                try await fixture.perform(action)
                run.steps.append(try await Step(action: action, observation: fixture.observe()))
            } catch {
                throw ModelViolation.invalid("Obligation \(run.actions + [action]): \(error)")
            }
        }
        return run
    }
}


extension ObligationNode {
    fileprivate var experiments: [Action] {
        switch outcome {
        case .new: return [.accept]
        case .done, .cancelled: return []
        case .open: break
        }

        var available = [Action]()
        if runningSender || runningReceiver {
            available.append(effects == 0 ? .apply : .confirm)
        } else {
            available.append(wake ? .start : .rescan)
            if effects == 0 { available.append(.cancel) }
            if !receiver { available.append(.handoff) }
        }
        if sender && receiver { available.append(.forgetSender) }
        if losses < 2 && (wake || runningSender || runningReceiver) { available.append(.interrupt) }
        return available
    }
}


struct ObligationCapture: Codable {
    let model: String
    let version: Int
    let runs: [ObligationRun]

    static func record(using graph: ModelGraph<ObligationNode>) async throws -> Self {
        var runs = [ObligationRun]()
        var frontier = [[ObligationNode.Action]]()
        for edge in graph.edges {
            let actions = graph.path(to: edge).map(\.action)
            runs.append(try await .execute(actions, targeting: edge.key, alternatives: &frontier))
        }

        frontier.append([])
        var seen = Set<[ObligationNode.Action]>()
        while let prefix = frontier.popLast() {
            guard seen.insert(prefix).inserted, seen.count <= 506 else {
                throw ModelViolation.invalid("I5: unexpected release prefix \(prefix)")
            }
            runs.append(try await .execute(prefix, alternatives: &frontier))
        }
        return Self(model: ObligationNode.model, version: 1, runs: runs)
    }
}


extension ModelGraph where N == ObligationNode {
    func verify(_ capture: ObligationCapture) throws {
        guard capture.model == N.model, capture.version == 1 else {
            throw ModelViolation.invalid("Obligation trace schema")
        }
        var planned = Dictionary(uniqueKeysWithValues: edges.map { ($0.key, $0) })
        var remaining = Set(try terminalRoutes())
        var observations = 0
        for run in capture.runs {
            let requirements: [String]
            if let key = run.edge {
                guard let edge = planned.removeValue(forKey: key), path(to: edge).map(\.action) == run.actions
                else { throw ModelViolation.invalid("I5: missing or duplicate step in \(key)") }
                requirements = try edge.requirements()
            } else {
                guard remaining.remove(run.actions) != nil else {
                    throw ModelViolation.invalid("I5: unexpected Swift history \(run.actions)")
                }
                requirements = [N.historyRule(run.actions)]
            }
            let trial = try Evidence.Trial(requirements)
            try verifySteps(run)
            observations += run.steps.count
            try trial.finish(.passed)
        }
        guard planned.isEmpty, remaining.isEmpty else {
            throw ModelViolation.invalid(
                "I5: missing \(planned.count) edges and \(remaining.count) histories"
            )
        }
        print(
            "Obligation: \(edges.count) paths, \(capture.runs.count - edges.count) Swift histories, \(observations) observations"
        )
    }

    func verifySteps(_ run: ObligationRun) throws {
        var audit = ObligationAudit()
        var candidates = try start("release", observed: run.initial)
        for (index, sample) in run.steps.enumerated() {
            do {
                try audit.check(sample)
                candidates = try step(candidates, ModelEvent(sample.action)) { $0 == sample.observation }
            } catch {
                let prefix = run.actions.prefix(index + 1).map(\.rawValue).joined(separator: "/")
                throw ModelViolation.invalid(
                    "Obligation \(prefix): \(error), observed \(sample.observation.key)"
                )
            }
        }
        guard candidates.count == 1 else { throw ModelViolation.invalid("Unresolved observation") }
    }
}


extension ModelConformance {
    @Test func obligation() async throws {
        let folder = try directory
        let graph = try ModelGraph<ObligationNode>.load(from: folder)
        let output = folder.appendingPathComponent("obligation-trace.json")
        let capture: ObligationCapture
        if let path = ProcessInfo.processInfo.environment["NETCOMPOSE_OBLIGATION_TRACE"] {
            capture = try ModelInput.decode(
                ObligationCapture.self,
                from: Data(contentsOf: URL(fileURLWithPath: path))
            )
        } else {
            capture = try await ObligationCapture.record(using: graph)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(capture).write(to: output, options: .atomic)
        }
        try graph.verify(capture)
        try checkMutations(capture, graph: graph)
    }
}
