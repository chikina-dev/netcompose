import Domain
import Foundation
@_spi(Orchestration) import Lifecycle

extension HostRetries {
    struct Fact: Hashable, Sendable, CustomStringConvertible {
        enum Need: String, Sendable { case available, allocation }

        let owner: Owner
        let target: ContainerID?
        let attempt: UUID
        let need: Need

        var description: String {
            let id = target?.description ?? "unknown"
            return "\(owner.project)/\(owner.service)/\(id)/\(attempt)/\(need.rawValue)"
        }
    }

    /// A stopped dependency without a retry can be started manually. A
    /// replacement with the same name cannot satisfy the old UID.
    func progress(
        members: [Owner: ContainerID],
        running: Set<Owner>,
        at now: Instant
    ) -> WaitGraph<Fact>.Diagnosis {
        var graph = WaitGraph<Fact>()
        var required = Set<Fact>()
        for (owner, entry) in entries {
            let attempt = entry.attempt
            let root = Fact(
                owner: owner,
                target: attempt.target,
                attempt: attempt.diagnosticID,
                need: .available
            )
            required.insert(root)
            guard members[owner] == attempt.target else { continue }
            let network = Fact(
                owner: owner,
                target: attempt.target,
                attempt: attempt.diagnosticID,
                need: .allocation
            )
            graph.register(network, via: entry.deadline > now ? .deadline(entry.deadline) : .enabled)

            var inputs: Set<Fact> = [network]
            for dependency in entry.waitingFor {
                let target = attempt.dependencyTargets[dependency.service]
                let producer = entries[dependency]?.attempt
                let fact = Fact(
                    owner: dependency,
                    target: target,
                    attempt: producer?.diagnosticID ?? attempt.diagnosticID,
                    need: .available
                )
                inputs.insert(fact)
                guard let target, dependency.project == owner.project, members[dependency] == target else {
                    continue
                }
                if running.contains(dependency) {
                    graph.register(fact, via: .observed)
                } else if producer == nil {
                    graph.register(fact, via: .external)
                }
            }
            graph.register(root, via: .requiring(inputs))
        }
        return graph.diagnose(required: required)
    }
}


extension Daemon {
    func restorationProgress() async -> String {
        guard hostRetries.hasWaiters else { return "" }
        let retries = hostRetries
        var members = [Owner: ContainerID]()
        var running = Set<Owner>()
        for workspace in workspaces.values {
            for member in await workspace.targets([]) {
                members[member.owner] = await member.containerID
                if member.availability.available(in: nil) != nil { running.insert(member.owner) }
            }
        }
        return retries.progress(members: members, running: running, at: clock.now).explanation
    }
}
