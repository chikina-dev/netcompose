import TestModel
import Testing

/// Model progress concerns reachable, unfinished work. Stuttering is
/// permitted, so even a single state can be a fair infinite execution.
private struct Progress<Node: ModelNode> {
    typealias Edge = ModelEdge<Node>

    private let open: Set<Node>
    private let outgoing: [Node: [Edge]]
    private let incoming: [Node: [Edge]]

    init(_ edges: [Edge], roots: Set<Node>, unfinished: (Node) -> Bool) {
        let successors = Dictionary(grouping: edges, by: \.source)
        let reachable = Self.closure(roots) { successors[$0, default: []].map(\.target) }
        open = reachable.filter(unfinished)
        outgoing = successors
        incoming = Dictionary(grouping: edges, by: \.target)
    }

    private static func closure(_ initial: Set<Node>, successors: (Node) -> [Node]) -> Set<Node> {
        var visited = initial
        var queue = Array(initial)
        while let node = queue.popLast() {
            for next in successors(node) where visited.insert(next).inserted { queue.append(next) }
        }
        return visited
    }

    func stranded(unless succeeds: (Node) -> Bool) -> Set<Node> {
        let terminal = Set(incoming.keys.filter(succeeds))
        let canFinish = Self.closure(terminal) { incoming[$0, default: []].map(\.source) }
        return open.subtracting(canFinish)
    }

    func trap(weak: [Node.Action], strong: [Node.Action] = []) -> Set<Node>? {
        var pending = open
        while let root = pending.first {
            let forward = Self.closure([root]) {
                outgoing[$0, default: []].map(\.target).filter(pending.contains)
            }
            let back = Self.closure([root]) {
                incoming[$0, default: []].map(\.source).filter(pending.contains)
            }
            let component = forward.intersection(back)
            pending.subtract(component)

            // Visit every state and every internal edge infinitely often.
            // Weak fairness only forces an exit if enabled everywhere.
            if weak.contains(where: { exits($0, from: component) == component }) { continue }

            // A strongly fair action enabled even intermittently must run.
            // If all such steps leave the component, a smaller trap can
            // exist only among the states that never enable the action.
            let excluded = strong.reduce(into: Set<Node>()) {
                $0.formUnion(exits($1, from: component))
            }
            if excluded.isEmpty { return component }
            pending.formUnion(component.subtracting(excluded))
        }
        return nil
    }

    private func exits(_ action: Node.Action, from component: Set<Node>) -> Set<Node> {
        var enabled = Set<Node>()
        for node in component {
            for edge in outgoing[node, default: []] where edge.action == action && edge.target != node {
                if component.contains(edge.target) { return [] }
                enabled.insert(node)
            }
        }
        return enabled
    }
}


extension Progress where Node == ObligationNode {
    fileprivate init(_ edges: [Edge]) {
        let roots = Set(edges.map(\.source).filter { $0.outcome == .new })
        self.init(edges, roots: roots, unfinished: { $0.outcome == .open })
    }

    fileprivate var stranded: Set<Node> { stranded { $0.outcome == .done || $0.outcome == .cancelled } }
    fileprivate var withoutCompletion: Set<Node> { stranded { $0.outcome == .done } }
    fileprivate var fairTrap: Set<Node>? { trap(weak: [.rescan, .start, .apply, .confirm]) }
}


extension ModelConformance {
    @Test func obligationProgress() throws {
        let graph = try ModelGraph<ObligationNode>.read(from: directory)
        let progress = Progress(graph.edges)
        try check(.reachableResolution) { try #require(progress.stranded.isEmpty) }
        try check(.completionWithoutCancellation) { try #require(progress.withoutCompletion.isEmpty) }
        try check(.weakFairness) { try #require(progress.fairTrap == nil) }

        try check(.missingRescan) {
            // Cancellation still offers an exit, but it is not mandatory.
            let lost = graph.edges.filter {
                !($0.action == .rescan && $0.source.losses == 1 && $0.source.effects == 0)
            }
            let mutant = Progress(lost)
            try #require(mutant.stranded.isEmpty)
            try #require(!mutant.withoutCompletion.isEmpty)
            let trap = try #require(mutant.fairTrap)
            try #require(trap.allSatisfy { $0.losses == 1 && !$0.wake && $0.effects == 0 })
        }
        try check(.missingConfirmation) {
            let lost = graph.edges.filter { !($0.action == .confirm && $0.source.losses == 2) }
            let mutant = Progress(lost)
            try #require(!mutant.stranded.isEmpty)
            try #require(mutant.fairTrap != nil)
        }
    }

    @Test func dependencyProgress() throws {
        let trial = try Evidence.Trial(["contract/dependency/fairCompletion"])
        let graph = try ModelGraph<DependencyNode>.read(from: directory)
        let initial = try #require(graph.edges.first { $0.source.guest == .staged && $0.source.notice })
        let progress = Progress(graph.edges, roots: [initial.source], unfinished: { !$0.consumed })
        let weak: [DependencyNode.Action] = [.publish, .restore, .scan]
        try #require(progress.stranded(unless: \.consumed).isEmpty)
        try #require(progress.trap(weak: weak, strong: [.attempt]) == nil)

        // Repeated loss and rediscovery admits infinite postponement under
        // weak fairness alone, even though a successful path exists.
        let trap = try #require(progress.trap(weak: weak + [.attempt]))
        try #require(trap.contains { $0.notice } && trap.contains { !$0.notice })
        let lost = graph.edges.filter { $0.action != .scan }
        let broken = Progress(lost, roots: [initial.source], unfinished: { !$0.consumed })
        try #require(!broken.stranded(unless: \.consumed).isEmpty)
        try #require(broken.trap(weak: weak, strong: [.attempt]) != nil)
        try trial.finish(.passed)
    }

    func check(_ check: ObligationNode.Check, _ body: () throws -> Void) throws {
        let trial = try Evidence.Trial([ObligationNode.rule(check)])
        try body()
        try trial.finish(.passed)
    }
}
