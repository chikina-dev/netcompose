/// State, input and effect names come from production. Expectations must
/// remain independent of the implementation under test.
package protocol NodeContract {
    associatedtype State: CaseIterable & Hashable & RawRepresentable where State.RawValue == String
    associatedtype Input: CaseIterable & Hashable & RawRepresentable where Input.RawValue == String
    associatedtype Effect: CaseIterable & Hashable & RawRepresentable where Effect.RawValue == String

    static var name: String { get }
    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State
    static func expected(_ state: State, _ input: Input) -> Expectation
}

package enum ExpectedStep<State, Effect> {
    case allow, deny
    case write(Effect, next: State)

    var decision: ObservedDecision<Effect> {
        switch self {
        case .allow: .allow
        case .deny: .deny
        case .write(let effect, _): .write(effect)
        }
    }
}

package enum ObservedDecision<Effect> {
    case allow, deny
    case write(Effect)
}

extension NodeContract {
    package typealias Delivery = EffectProbe<Effect>.Delivery
    package typealias Expectation = ExpectedStep<State, Effect>
    package typealias Decision = ObservedDecision<Effect>
    package typealias Graph = FiniteExploration<State, Input, Delivery>

    private static var root: String { "node/\(name)" }

    private static func state(_ state: State) -> String {
        "\(root)/state/\(state.rawValue)"
    }

    private static func input(_ state: State, _ input: Input) -> String {
        "\(root)/input/\(state.rawValue)/\(input.rawValue)"
    }

    private static func transition(
        _ state: State,
        _ input: Input,
        _ delivery: Delivery,
        decision: Decision,
        to destination: State
    ) -> String {
        let prefix = "\(root)/transition/\(state.rawValue)/\(input.rawValue)"
        switch decision {
        case .allow: return "\(prefix)/allow->\(destination.rawValue)"
        case .deny: return "\(prefix)/deny->\(destination.rawValue)"
        case .write(let effect):
            return "\(prefix)/\(effect.rawValue)/\(delivery.rawValue)->\(destination.rawValue)"
        }
    }

    private static func effect(_ effect: Effect, _ delivery: Delivery) -> String {
        "\(root)/effect/\(effect.rawValue)/\(delivery.rawValue)"
    }

    package static func contract(_ effect: Effect, _ delivery: Delivery) -> String {
        "\(root)/contract/\(effect.rawValue)/\(delivery.rawValue)"
    }

    package static func recovery(_ effect: Effect, _ delivery: Delivery) -> String {
        "\(root)/recovery/\(effect.rawValue)/\(delivery.rawValue)"
    }


    package static var explorationRules: [String] {
        var result = State.allCases.map(state)
        for phase in State.allCases {
            for event in Input.allCases {
                result.append(input(phase, event))
                let rule = expected(phase, event)
                switch rule {
                case .allow, .deny:
                    result.append(transition(phase, event, .success, decision: rule.decision, to: phase))
                case .write(let effect, let next):
                    for delivery in Delivery.allCases {
                        let target =
                            delivery == .success ? next : reopened(phase, after: effect, delivery: delivery)
                        result.append(transition(phase, event, delivery, decision: rule.decision, to: target))
                    }
                }
            }
        }
        for operation in Effect.allCases {
            result += Delivery.allCases.map { effect(operation, $0) }
        }
        return result
    }

    package static var rules: [String] {
        var result = explorationRules
        for operation in Effect.allCases {
            for delivery in Delivery.allCases {
                result.append(contract(operation, delivery))
                if delivery != .success { result.append(recovery(operation, delivery)) }
            }
        }
        return result
    }

    package static func observed(in graph: Graph.Result, decision: (State, Input) -> Decision) -> Set<String>
    {
        var covered = Set(graph.paths.keys.map(state))
        for (step, destination) in graph.edges {
            covered.insert(input(step.state, step.input))
            let actual = decision(step.state, step.input)
            covered.insert(
                transition(step.state, step.input, step.outcome, decision: actual, to: destination)
            )
            if case .write(let operation) = actual {
                covered.insert(effect(operation, step.outcome))
            }
        }
        return covered
    }
}
