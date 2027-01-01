/// Each state is expanded once. Every edge, including a self-loop or a
/// second route to an existing state, still goes through the contract.
package struct FiniteExploration<State, Input, Outcome>
where State: Hashable & CaseIterable, Input: Hashable & CaseIterable, Outcome: Hashable {
    package struct Step: Hashable {
        package let state: State
        package let input: Input
        package let outcome: Outcome
    }

    package struct Result {
        package let paths: [State: [Step]]
        package let edges: [Step: State]
    }

    package static func run(
        from roots: [State],
        outcomes: (State, Input) -> [Outcome],
        verify: (Step) throws -> State
    ) throws -> Result {
        let states = Set(State.allCases)
        let inputs = Array(Input.allCases)
        guard !roots.isEmpty, !inputs.isEmpty, Set(inputs).count == inputs.count,
            states.count == State.allCases.count, Set(roots).isSubset(of: states)
        else { throw ExplorationFailure.unclassified("Invalid state, input or initial state set") }

        var queue = [(state: State, path: [Step])]()
        var paths = [State: [Step]]()
        var edges = [Step: State]()
        for root in roots where paths[root] == nil {
            queue.append((root, []))
            paths[root] = []
        }

        var index = 0
        while index < queue.count {
            let (state, prefix) = queue[index]
            index += 1

            for input in inputs {
                let variants = outcomes(state, input)
                guard !variants.isEmpty, Set(variants).count == variants.count else {
                    throw ExplorationFailure.unclassified(
                        "Missing or duplicate outcomes for \(state) + \(input)"
                    )
                }

                for outcome in variants {
                    let step = Step(state: state, input: input, outcome: outcome)
                    let next: State
                    do {
                        next = try verify(step)
                    } catch {
                        let path = (prefix + [step]).map { "\($0.state) + \($0.input) [\($0.outcome)]" }
                        throw ExplorationFailure.violation(path: path, reason: String(describing: error))
                    }
                    guard states.contains(next) else {
                        throw ExplorationFailure.unclassified("Undeclared destination \(next)")
                    }
                    edges[step] = next
                    if paths[next] == nil {
                        let path = prefix + [step]
                        paths[next] = path
                        queue.append((next, path))
                    }
                }
            }
        }

        let missing = State.allCases.filter { paths[$0] == nil }
        guard missing.isEmpty else { throw ExplorationFailure.unreached(String(describing: missing)) }
        return Result(paths: paths, edges: edges)
    }
}

package enum ExplorationFailure: Error, Equatable {
    case unclassified(String)
    case unreached(String)
    case violation(path: [String], reason: String)
}
