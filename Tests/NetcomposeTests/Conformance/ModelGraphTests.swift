import Foundation
import TestModel
import Testing

// Synthetic inputs exercise graph validation independently of the model adapters.
private struct SampleNode: ModelNode {
    enum Action: String, Codable, CaseIterable { case launch, read, advance, race }

    static let model = "Sample"
    static let contexts: Set<String> = ["current"]
    static let launch = Action.launch

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        switch action {
        case .launch, .read, .advance: outcome == .ok ? .one : .reject
        case .race: outcome == .raced ? .alternatives : .reject
        }
    }

    var context: String { "current" }
    let key: String
    let view: Int
}

struct ModelGraphTests {
    private typealias Edge = ModelEdge<SampleNode>
    private typealias Graph = ModelGraph<SampleNode>
    private let first = SampleNode(key: "initial", view: 0)
    private let left = SampleNode(key: "left", view: 1)
    private let right = SampleNode(key: "right", view: 2)

    private var rows: [Edge] {
        [
            Edge(action: .launch, outcome: .ok, source: first, target: first),
            Edge(action: .read, outcome: .ok, source: first, target: first),
            Edge(action: .advance, outcome: .ok, source: first, target: first),
            Edge(action: .race, outcome: .raced, source: first, target: left),
            Edge(action: .race, outcome: .raced, source: first, target: right),
            Edge(action: .read, outcome: .ok, source: left, target: left),
            Edge(action: .read, outcome: .ok, source: right, target: right),
        ]
    }

    private func load(_ workers: [[Edge]], count: Int = 7, version: Int = 2) throws -> Graph {
        let export = ModelExport(
            model: "Sample",
            version: version,
            nodeCount: 3,
            generated: count,
            workers: workers
        )
        return try Graph(data: JSONEncoder().encode(export))
    }

    @Test func workersPreserveDistinctActionsAndCandidateHistory() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/graph -> preserve labelled edges and narrow alternatives"
        ])
        let graph = try load([rows])
        let parallel = try load([Array(rows.reversed()), [rows[0]]])
        try #require(try graph.canonical() == parallel.canonical())
        try #require(graph.edges.count == 6)
        let root = try graph.start("current", observed: 0)
        let choices = try graph.step(root, ModelEvent(.race, .raced)) { _ in true }
        try #require(choices == [left, right])
        let observed = try graph.step(choices, ModelEvent(.read)) { $0 == 2 }
        try #require(observed == [right])
        try #require(throws: ModelViolation.self) { try graph.step(observed, ModelEvent(.read)) { $0 == 1 } }
        try trial.finish(.passed)
    }

    @Test func changedTerminalObservationRequiresAnExplanation() throws {
        func edge(terminal: Bool) -> ModelEdge<ActivationNode> {
            let view = ActivationNode.View(
                decision: .none,
                published: true,
                first: .exited,
                second: .stopped,
                created: true,
                launches: 4,
                terminal: terminal
            )
            let state = ActivationNode(phase: .published, job: .waiting, stopped: true, view: view)
            return ModelEdge(action: .read, outcome: .ok, source: state, target: state)
        }
        let before = edge(terminal: false)
        let after = edge(terminal: true)
        try #require(before.key == after.key)
        let diff = try ScopeRevision(previous: Set(before.requirements()), current: Set(after.requirements()))
        try #require(diff.removed.count == 1 && diff.added.count == 1)
        try #require(diff.removed[0].contains("\"terminal\":false"))
        try #require(diff.added[0].contains("\"terminal\":true"))
    }

    @Test func unknownObservationsCannotDisappearDuringDecoding() throws {
        let trial = try Evidence.Trial(["boundary/constructed/graph -> reject unknown observations"])
        let state = ActivationNode(
            phase: .published,
            job: .waiting,
            stopped: true,
            view: .init(
                decision: .none,
                published: true,
                first: .exited,
                second: .stopped,
                created: true,
                launches: 4,
                terminal: false
            )
        )
        let original = try JSONEncoder().encode(state)
        try #require(try ModelInput.decode(ActivationNode.self, from: original) == state)
        var node = try #require(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        var view = try #require(node["view"] as? [String: Any])
        view["requiresConfirmation"] = true
        node["view"] = view
        let changed = try JSONSerialization.data(withJSONObject: node)
        try #require(throws: ModelViolation.self) {
            try ModelInput.decode(ActivationNode.self, from: changed)
        }
        try trial.finish(.passed)
    }

    @Test func invalidModelCannotContributeEvidence() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/graph -> reject incomplete or ambiguous exports"
        ])
        try #require(throws: ModelViolation.self) { try load([rows], version: 1) }
        try #require(throws: ModelViolation.self) { try load([rows], count: 8) }
        let extra = Edge(action: .advance, outcome: .ok, source: first, target: left)
        try #require(throws: ModelViolation.self) { try load([rows, [extra]], count: 8) }
        let invalid = Edge(action: .read, outcome: .raced, source: first, target: left)
        try #require(throws: ModelViolation.self) { try load([rows, [invalid]], count: 8) }
        var disconnected = rows
        disconnected.remove(at: 3)
        try #require(throws: ModelViolation.self) { try load([disconnected], count: 6) }
        try trial.finish(.passed)
    }
}


/// Recompute the export totals so the input is internally consistent.
/// The independent model size or a structural invariant must still reject it.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["NETCOMPOSE_EXPLORE_SECONDS"] != nil
            && ProcessInfo.processInfo.environment["NETCOMPOSE_MODELS"] != nil
    )
)
func mutateFormalGraphs() throws {
    let directory = try ModelConformance().directory

    func check<N: Specification>(_ type: N.Type) throws -> Int {
        let graph = try ModelGraph<N>.read(from: directory)
        let export = try JSONDecoder().decode(ModelExport<N>.self, from: graph.canonical())
        let rows = try #require(export.workers.first)
        let encoder = JSONEncoder()
        for i in rows.indices where rows[i].action != N.launch {
            var reduced = rows
            let removed = reduced.remove(at: i)
            let mutant = ModelExport<N>(
                model: N.model,
                version: export.version,
                nodeCount: Set(reduced.map(\.target)).count,
                generated: reduced.count,
                workers: [reduced]
            )
            let data = try encoder.encode(mutant)
            try #require(throws: ModelViolation.self, "\(N.model) accepted deletion of \(removed.key)") {
                try ModelGraph<N>.validated(data)
            }
        }
        return graph.edges.count
    }

    let count =
        try check(CommitState.self) + check(AdmissionNode.self) + check(OwnershipNode.self)
        + check(RestartState.self) + check(ActivationNode.self) + check(RecoveryNode.self)
        + check(ObligationNode.self) + check(DependencyNode.self)
    print("Detected \(count) single-edge deletions")
}
