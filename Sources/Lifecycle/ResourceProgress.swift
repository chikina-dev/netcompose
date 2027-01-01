import Domain
import Foundation

/// One vertex names the observation required of an owner in a specific
/// transaction. Two attempts on the same disk must not satisfy each other.
package struct ResourceFact: Hashable, Sendable, CustomStringConvertible {
    package let key: ResourceKey
    package let attempt: UUID?

    package init(_ key: ResourceKey, attempt: UUID? = nil) {
        self.key = key
        self.attempt = attempt
    }

    package var description: String {
        let role: String
        switch key {
        case .network(let tx): role = "\(tx)/prepared"
        case .project(let tx): role = "\(tx)/decision"
        case .container(let tx, let member): role = "\(tx)/\(member.id)/\(member.name)/settlement"
        case .disk(let tx, let member): role = "\(tx)/\(member.id)/\(member.name)/disk"
        case .allocation(let tx, let member): role = "\(tx)/\(member.id)/\(member.name)/allocation"
        }
        return role + (attempt.map { "/\($0)" } ?? "")
    }
}


package typealias ResourceProgress = WaitGraph<ResourceFact>

/// Diagnostic only. Each alternative is a sufficient producer, and all
/// prerequisites inside one alternative are necessary. An absent producer
/// is different from a producer waiting for time or external recovery.
package struct WaitGraph<Fact: Hashable & Sendable & CustomStringConvertible>: Sendable {
    package enum Producer: Sendable {
        case observed, enabled, external
        case deadline(ContinuousClock.Instant)
        case requiring(Set<Fact>)
    }

    package struct Diagnosis: Sendable {
        package let reachable: Set<Fact>
        package let missing: Set<Fact>
        package let cycles: [Set<Fact>]

        package var explanation: String {
            func names(_ facts: Set<Fact>) -> String {
                facts.map(\.description).sorted().joined(separator: ", ")
            }
            var reasons = cycles.map { "Closed wait: " + names($0) }.sorted()
            if !missing.isEmpty { reasons.append("Unregistered wait: " + names(missing)) }
            return reasons.joined(separator: ". ")
        }
    }

    private var sources = [Fact: [Producer]]()

    package init() {}

    package mutating func register(_ fact: Fact, via producer: Producer) {
        sources[fact, default: []].append(producer)
    }

    package func diagnose(required: Set<Fact>) -> Diagnosis {
        var reachable = Set<Fact>()
        var requirements = [Fact: [Set<Fact>]]()
        for (fact, alternatives) in sources {
            for alternative in alternatives {
                switch alternative {
                case .observed, .enabled, .external, .deadline: reachable.insert(fact)
                case .requiring(let inputs): requirements[fact, default: []].append(inputs)
                }
            }
        }
        var count: Int
        repeat {
            count = reachable.count
            for (fact, alternatives) in requirements where !reachable.contains(fact) {
                if alternatives.contains(where: { $0.isSubset(of: reachable) }) { reachable.insert(fact) }
            }
        } while count < reachable.count

        // Keep only the unexplained waits of the requested roots. A missing
        // input on an unused alternative is not a reason to block an owner.
        let remaining = required.subtracting(reachable)
        let unresolved = closure(remaining) { fact in
            Set(requirements[fact, default: []].joined()).subtracting(reachable)
        }
        let missing = unresolved.subtracting(sources.keys)
        var candidates = unresolved.subtracting(missing)
        // Remove open alternatives before computing components. This can
        // expose a smaller, closed cycle inside a larger connected set.
        repeat {
            count = candidates.count
            let open = candidates.filter { fact in
                requirements[fact, default: []].contains { $0.isDisjoint(with: candidates) }
            }
            candidates.subtract(open)
        } while candidates.count < count

        var cycles = [Set<Fact>]()
        while let root = candidates.first {
            let forward = closure([root]) { fact in
                Set(requirements[fact, default: []].joined()).intersection(candidates)
            }
            let component = closure([root]) { fact in
                forward.filter { key in
                    requirements[key, default: []].contains { $0.contains(fact) }
                }
            }
            candidates.subtract(component)
            // Every producer of every member must need an internal fact.
            // Otherwise this component has an exit and is not a closed cycle.
            if component.allSatisfy({ member in
                requirements[member, default: []].allSatisfy { !$0.isDisjoint(with: component) }
            }) {
                cycles.append(component)
            }
        }
        return Diagnosis(reachable: reachable, missing: missing, cycles: cycles)
    }

    private func closure(
        _ initial: Set<Fact>,
        expanding inputs: (Fact) -> Set<Fact>
    ) -> Set<Fact> {
        var result = initial
        var todo = Array(initial)
        while let next = todo.popLast() {
            for key in inputs(next) where result.insert(key).inserted { todo.append(key) }
        }
        return result
    }
}


extension CandidateSnapshot {
    package func progress(
        registered: Set<ResourceKey>,
        deadlines: [ResourceKey: ContinuousClock.Instant] = [:]
    ) -> ResourceProgress.Diagnosis {
        func fact(_ key: ResourceKey) -> ResourceFact {
            switch key {
            case .project, .network: return ResourceFact(key)
            case .container(_, let target), .allocation(_, let target), .disk(_, let target):
                return ResourceFact(key, attempt: status.members[target.name]?.attempt)
            }
        }

        var graph = ResourceProgress()
        for key in keys where registered.contains(key) {
            switch readiness(of: key) {
            case .complete: graph.register(fact(key), via: .observed)
            case .ready:
                if let time = deadlines[key] {
                    graph.register(fact(key), via: .deadline(time))
                } else {
                    graph.register(fact(key), via: .enabled)
                }
            case .waiting(let dependencies):
                graph.register(fact(key), via: .requiring(Set(dependencies.map(fact))))
            case .invalid: break
            }
        }
        return graph.diagnose(required: [fact(.project(request.id))])
    }
}
