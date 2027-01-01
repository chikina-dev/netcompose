import Foundation

enum ModelViolation: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        switch self {
        case .invalid(let reason): reason
        }
    }
}

/// Decodable ignores unknown fields. Check the full wire representation
/// before either graph normalization or replay can discard an observation.
enum ModelInput {
    static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try JSONDecoder().decode(type, from: data)
        let encoded = try JSONEncoder().encode(value)
        guard let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
            original.isEqual(try JSONSerialization.jsonObject(with: encoded))
        else { throw ModelViolation.invalid("Unrecognized or lossy fields in \(type)") }
        return value
    }
}


enum ModelDelivery: String, Codable, CaseIterable { case ok, before, after, raced }
enum ModelCardinality { case one, alternatives, reject }

protocol ModelNode: Hashable, Codable {
    associatedtype Action: RawRepresentable & Codable & CaseIterable & Hashable
    where Action.RawValue == String
    associatedtype View: Hashable & Codable
    static var model: String { get }
    static var launch: Action { get }
    static var contexts: Set<String> { get }
    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality
    var context: String { get }
    var key: String { get }
    var view: View { get }
}

struct ModelEvent<N: ModelNode>: Hashable {
    let action: N.Action
    let outcome: ModelDelivery
    init(_ action: N.Action, _ outcome: ModelDelivery = .ok) {
        self.action = action
        self.outcome = outcome
    }
    var label: String { action.rawValue + "/" + outcome.rawValue }
}

struct ModelEdge<N: ModelNode>: Hashable, Codable {
    let action: N.Action
    let outcome: ModelDelivery
    let source, target: N
    var input: ModelEvent<N> { ModelEvent(action, outcome) }
    var key: String { "\(source.context)/\(source.key)/\(input.label) -> \(target.key)" }
}

struct ModelExport<N: ModelNode>: Codable {
    let model: String
    let version, nodeCount, generated: Int
    let workers: [[ModelEdge<N>]]
}

// One case per labelled edge, even if the shortest prefixes overlap.
struct ModelGraph<N: ModelNode> {
    private let roots: [String: N]
    let edges: [ModelEdge<N>]
    private let next: [N: [ModelEvent<N>: Set<N>]]
    private let routes: [N: [ModelEdge<N>]]

    var stateCount: Int { routes.count }

    init(data: Data) throws {
        let input = try ModelInput.decode(ModelExport<N>.self, from: data)
        guard input.model == N.model, input.version == 2, !input.workers.isEmpty, !N.contexts.isEmpty else {
            throw ModelViolation.invalid("schema")
        }
        let rows = Set(input.workers.joined())
        let nodes = Set(rows.map(\.target))
        let starts = rows.filter { $0.action == N.launch }
        let edges = rows.filter { $0.action != N.launch }.sorted { $0.key < $1.key }
        guard input.generated == rows.count, input.nodeCount == nodes.count,
            Set(nodes.map { $0.context + "/" + $0.key }).count == nodes.count,
            Set(rows.map(\.action)) == Set(N.Action.allCases),
            starts.count == N.contexts.count, Set(starts.map(\.source.context)) == N.contexts,
            starts.allSatisfy({ $0.outcome == .ok && $0.source == $0.target })
        else { throw ModelViolation.invalid("incomplete graph or inconsistent view") }

        var next = [N: [ModelEvent<N>: Set<N>]]()
        for e in edges {
            guard e.source.context == e.target.context else { throw ModelViolation.invalid("context change") }
            switch N.allows(e.action, e.outcome) {
            case .reject: throw ModelViolation.invalid("unsupported input \(e.input.label)")
            case .one where next[e.source]?[e.input] != nil:
                throw ModelViolation.invalid("unexpected non-determinism \(e.input.label)")
            case .one, .alternatives: break
            }
            next[e.source, default: [:]][e.input, default: []].insert(e.target)
        }

        // Enumeration order is stable across TLC workers and independent of input order.
        let roots = Dictionary(uniqueKeysWithValues: starts.map { ($0.source.context, $0.source) })
        let order = N.Action.allCases.flatMap { a in ModelDelivery.allCases.map { ModelEvent<N>(a, $0) } }
        var queue = roots.values.sorted { $0.context < $1.context }
        var paths = Dictionary(uniqueKeysWithValues: queue.map { ($0, [ModelEdge<N>]()) })
        var index = 0
        while index < queue.count {
            let s = queue[index]
            index += 1
            for input in order {
                guard let choices = next[s]?[input] else { continue }
                for t in choices.sorted(by: { $0.key < $1.key }) where paths[t] == nil {
                    let step = ModelEdge<N>(
                        action: input.action,
                        outcome: input.outcome,
                        source: s,
                        target: t
                    )
                    paths[t] = paths[s]! + [step]
                    queue.append(t)
                }
            }
        }
        guard Set(paths.keys) == nodes, edges.allSatisfy({ paths[$0.source] != nil })
        else { throw ModelViolation.invalid("unreachable edge") }
        self.roots = roots
        self.routes = paths
        self.edges = edges
        self.next = next
    }

    func path(to edge: ModelEdge<N>) -> [ModelEdge<N>] { routes[edge.source]! + [edge] }

    func canonical() throws -> Data {
        let starts = roots.keys.sorted().map { id in
            ModelEdge<N>(action: N.launch, outcome: .ok, source: roots[id]!, target: roots[id]!)
        }
        let data = ModelExport(
            model: N.model,
            version: 2,
            nodeCount: routes.count,
            generated: edges.count + starts.count,
            workers: [starts + edges]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(data)
    }

    func start(_ context: String, observed: N.View) throws -> Set<N> {
        guard let state = roots[context], state.view == observed else {
            throw ModelViolation.invalid("initial view")
        }
        return [state]
    }

    // Do not pick a witness here. Keep every successor consistent with the observation.
    func step(_ prior: Set<N>, _ input: ModelEvent<N>, matching: (N.View) -> Bool) throws -> Set<N> {
        var possible = Set<N>()
        for s in prior {
            if let choices = next[s]?[input] { possible.formUnion(choices.filter { matching($0.view) }) }
        }
        guard !possible.isEmpty else { throw ModelViolation.invalid("no successor for \(input.label)") }
        return possible
    }
}
