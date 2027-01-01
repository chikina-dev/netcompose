/// Each active endpoint owns a lease. A missing detach leaves an
/// attachment on a stopped guest until reconciliation or a fresh start.
package struct TopologyScenario: Codable, Hashable, Sendable {
    package enum Layout: String, Codable, CaseIterable, Sendable {
        case services, separateProjects, twoInterfaces, builder

        var endpoints: [Endpoint] {
            switch self {
            case .services, .separateProjects: [.app, .peer]
            case .twoInterfaces, .builder: [.app]
            }
        }
    }

    package enum Endpoint: String, Codable, Sendable { case app, peer }
    package enum Phase: String, Codable, Sendable { case active, stopped, stale }
    package enum Command: String, Codable, CaseIterable, Sendable {
        case start, restart, stop, loseDetach, recover, retryDetach, retryLostReply

        package var recovery: Bool { self == .recover || self == .retryDetach || self == .retryLostReply }
    }

    package struct Step: Codable, Hashable, Sendable {
        package let command: Command
        package let target: Endpoint
        package var label: String { "\(target.rawValue).\(command.rawValue)" }
    }

    package struct State: Hashable, Sendable {
        package init() {}

        package var app = Phase.active
        package var peer = Phase.active

        package subscript(_ target: Endpoint) -> Phase {
            get { target == .app ? app : peer }
            set { if target == .app { app = newValue } else { peer = newValue } }
        }

        var label: String { "\(app.rawValue)-\(peer.rawValue)" }

        package func applying(_ step: Step) -> State? {
            var next = self
            switch step.command {
            case .start: next[step.target] = .active
            case .stop: next[step.target] = .stopped
            case .restart:
                next[step.target] = .active
            case .loseDetach:
                guard self[step.target] == .active else { return nil }
                next[step.target] = .stale
            case .recover, .retryDetach, .retryLostReply:
                if app == .stale { next.app = .stopped }
                if peer == .stale { next.peer = .stopped }
            }
            return next
        }
    }

    package let layout: Layout
    package let steps: [Step]
    package private(set) var seed: UInt64?
    package var id: String {
        layout.rawValue + "-" + (seed.map(String.init) ?? steps.map(\.label).joined(separator: "-"))
    }
    package var rule: String {
        let initial = steps.dropLast().reduce(State()) { $0.applying($1) ?? $0 }
        let last = steps[steps.count - 1]
        let outcome = initial.applying(last)?.label ?? "reject"
        return "topology/\(layout)/\(initial.label)/\(last.label) -> \(outcome)"
    }

    package static let required = Layout.allCases.flatMap(witnesses)

    private static func inputs(_ layout: Layout, _ state: State) -> [Step] {
        layout.endpoints.flatMap { endpoint in
            Command.allCases.compactMap { command -> Step? in
                if command.recovery && endpoint != .app { return nil }
                if command == .loseDetach && state[endpoint] != .active { return nil }
                if command == .retryDetach || command == .retryLostReply {
                    guard layout.endpoints.contains(where: { state[$0] == .stale }) else { return nil }
                }
                return Step(command: command, target: endpoint)
            }
        }
    }

    package static func generate(seed: UInt64) -> Self {
        var random = seed
        func draw<T>(_ values: [T]) -> T {
            random = random &* 6_364_136_223_846_793_005 &+ 1
            return values[Int((random >> 32) % UInt64(values.count))]
        }
        let layout = draw(Layout.allCases)
        var state = State()
        var steps = [Step]()
        for _ in 0..<12 {
            let step = draw(inputs(layout, state))
            steps.append(step)
            state = state.applying(step) ?? state
        }
        return Self(layout: layout, steps: steps, seed: seed)
    }

    package func shorterCandidates() -> [Self] {
        guard steps.count > 1 else { return [] }
        return steps.indices.compactMap { index in
            var path = steps
            path.remove(at: index)
            var state = State()
            for event in path {
                guard Self.inputs(layout, state).contains(event) else { return nil }
                state = state.applying(event) ?? state
            }
            return Self(layout: layout, steps: path, seed: seed)
        }
    }

    private static func witnesses(_ layout: Layout) -> [Self] {
        var seen: Set<State> = [State()]
        var queue: [(State, [Step])] = [(State(), [])]
        var result = [Self]()
        var cursor = 0
        while cursor < queue.count {
            let (source, prefix) = queue[cursor]
            cursor += 1
            for step in inputs(layout, source) {
                let path = prefix + [step]
                result.append(Self(layout: layout, steps: path))
                if let next = source.applying(step), seen.insert(next).inserted {
                    queue.append((next, path))
                }
            }
        }
        return result
    }
}
