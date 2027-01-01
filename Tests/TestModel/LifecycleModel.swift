package enum LifecycleModel {
    package enum State: String, CaseIterable, Codable, Sendable {
        case absent, creating, created, starting, running, stopping, stopped, exited, removing, failed
    }

    package enum Event: String, CaseIterable, Codable, Sendable {
        case preparing, prepared, starting, started, stopping, stopped, exited, removing, removed, failed
    }

    package struct Input: Hashable, Sendable {
        package let state: State
        package let event: Event

        package var destination: State? {
            if event == .failed { return .failed }
            return transitions[state]?[event]
        }
    }

    private static let transitions: [State: [Event: State]] = [
        .absent: [.preparing: .creating],
        .creating: [.prepared: .created],
        .created: [.starting: .starting, .removing: .removing],
        .starting: [.started: .running],
        .running: [.stopping: .stopping, .exited: .exited],
        .stopping: [.stopped: .stopped],
        .stopped: [.starting: .starting, .removing: .removing],
        .exited: [.starting: .starting, .removing: .removing],
        .removing: [.removed: .absent],
        .failed: [:],
    ]

    package static let inputs = State.allCases.flatMap { state in
        Event.allCases.map { Input(state: state, event: $0) }
    }

    package static let adjacent = Set(
        inputs.flatMap { first in
            inputs.filter { $0.state == first.destination }.map { [first, $0] }
        }
    )

    /// Each witness reaches a distinct state and incoming event. Appending
    /// every possible input covers adjacent edges, including self-loops.
    package static func witnesses() -> [[Input]] {
        var queue: [(State, [Input])] = [(.absent, [])]
        var explored = Set<Input>()
        var result = [[Input]]()
        var index = 0
        while index < queue.count {
            let (state, path) = queue[index]
            index += 1
            for event in Event.allCases {
                let input = Input(state: state, event: event)
                result.append(path + [input])
                if let next = input.destination, explored.insert(input).inserted {
                    queue.append((next, path + [input]))
                }
            }
        }
        return result
    }
}
