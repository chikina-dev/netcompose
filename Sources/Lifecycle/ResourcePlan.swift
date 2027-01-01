import Domain
import Foundation

/// Immutable desires are addressed by transaction and owner. The storage
/// adapter binds vacant names to their reserved identities on admission.
package struct ProjectIntent: Sendable, Codable, Equatable {
    package enum Demand: String, Codable, Sendable {
        case preserve, create, launch, replace, remove
        package var starts: Bool { self == .create || self == .launch || self == .replace }
    }

    package struct Predecessor: Sendable, Codable, Equatable {
        package let target: ContainerID
        package let request: TransactionID?
        package let retry: RestartHistory?
    }

    package struct Member: Sendable, Codable, Equatable {
        package let predecessor: Predecessor?
        package let demand: Demand
        package fileprivate(set) var boot: BootConfig?
        package let imageSource: Spec?
        package let prior: ContainerID?
        package let preserving: PublishedGeneration?
        // nil keeps an existing attachment. An empty list requests a
        // local binding only and never participates in a networkd batch.
        package let allocation: [Attachment]?

        package var needsNetworkGrant: Bool { allocation?.isEmpty == false }
    }

    let deliveryOwner: UUID
    package let foregroundOwners: [String: UUID]?
    package let operation: UUID?
    package let order: [String]
    package let action: Action
    package private(set) var members: [String: Member]

    /// The expected group is derived independently of delivery order.
    package func networkRequirements(in project: String) throws -> [Owner: [Attachment]] {
        var expected = [Owner: [Attachment]]()
        for (name, member) in members {
            guard let links = member.allocation else { continue }
            guard action == .up, member.demand.starts,
                (member.imageSource ?? member.boot?.spec)?.networks == links,
                Set(links.map(\.network.name)).count == links.count
            else { throw Problem("Unverified allocation declaration: \(name)") }
            if !links.isEmpty { expected[Owner(project: project, service: name)] = links }
        }
        return expected
    }

    package var needsImages: Bool {
        members.values.contains { $0.imageSource != nil && $0.boot == nil }
    }

    package func resolving(_ images: [String: BootConfig]) throws -> Self {
        guard action == .up, operation != nil, needsImages, Set(images.keys) == Set(members.keys) else {
            throw Problem("Incomplete image resolution")
        }
        var resolved = self
        for (name, image) in images {
            guard let member = members[name], member.boot == nil, member.imageSource == image.spec else {
                throw Problem("Image declaration changed: \(name)")
            }
            resolved.members[name]?.boot = image
        }
        return resolved
    }
    package let foreground: Bool

    package init(
        _ work: [Work],
        foreground: Bool,
        predecessors: [String: Predecessor] = [:],
        assignment: CandidateAssignment? = nil
    ) throws {
        guard let first = work.first else { throw Problem("Empty candidate") }
        order = work.map(\.change.owner.service)
        deliveryOwner = assignment?.id ?? UUID()
        foregroundOwners =
            foreground
            ? Dictionary(
                work.map { ($0.change.owner.service, $0.controller.identity) },
                uniquingKeysWith: { first, _ in first }
            ) : nil
        operation = first.command?.submission?.id
        action = first.change.action
        self.foreground = foreground
        var result = [String: Member]()
        for item in work {
            let change = item.change
            guard change.action == action, change.owner.project == first.change.owner.project,
                item.command?.submission?.id == operation, result[change.owner.service] == nil
            else { throw Problem("Conflicting project participants") }
            let demand: Demand
            if change.steps.contains(.remove) {
                demand = .remove
            } else if change.steps.contains(.prepare) {
                demand = .create
            } else if change.stopBeforeStart {
                demand = .replace
            } else if change.steps.contains(.start) {
                demand = .launch
            } else {
                demand = .preserve
            }
            let predecessor = predecessors[change.owner.service]
            if let predecessor {
                guard predecessor.target == change.prior?.id, demand.starts,
                    action == .start || action == .restart
                else { throw Problem("Stale predecessor") }
            }
            result[change.owner.service] = Member(
                predecessor: predecessor,
                demand: demand,
                boot: change.boot,
                imageSource: change.imageSource,
                prior: change.prior?.id,
                preserving: change.preserving,
                allocation: action == .up ? change.reservation : nil
            )
        }
        members = result
    }
}

/// No handles, continuations or effects live in the input to a rule.
package struct MemberFacts: Equatable, Sendable {
    package let demand: ProjectIntent.Demand
    package let activation: ActivationStatus
    package let ownsVM: Bool
    package let replacementStopped: Bool
    package let allocationReady: Bool
    package let stopRequested: Bool
    package let dependencyFailed: String?

    package init(
        demand: ProjectIntent.Demand,
        activation: ActivationStatus,
        ownsVM: Bool,
        replacementStopped: Bool,
        allocationReady: Bool,
        stopRequested: Bool,
        dependencyFailed: String?
    ) {
        self.demand = demand
        self.activation = activation
        self.ownsVM = ownsVM
        self.replacementStopped = replacementStopped
        self.allocationReady = allocationReady
        self.stopRequested = stopRequested
        self.dependencyFailed = dependencyFailed
    }

    package enum Proposal: Equatable, Sendable {
        case stopReplacement, stop, fence, enroll, dispatch
        case acquire
        case createDisk, checkpoint
        case unavailable(String)
        case satisfied
    }

    package var proposal: Proposal {
        switch demand {
        case .preserve: return .satisfied
        case .remove:
            if !stopRequested { return .fence }
            return ownsVM ? .stop : .satisfied
        case .replace where !replacementStopped: return .stopReplacement
        case .create, .launch, .replace:
            if let dependencyFailed { return .unavailable(dependencyFailed) }
            if !allocationReady { return .acquire }
            switch activation {
            case .absent: return .enroll
            case .waitingForDisk: return .createDisk
            case .waitingForLog: return .checkpoint
            case .prepared: return .dispatch
            case .resident: return .satisfied
            }
        }
    }
}


package enum DiskDeclaration: Codable, Equatable, Sendable { case materialize, checkpoint, verify }

extension ProjectIntent {
    package func validate(
        order: [String],
        observations: [String: CandidateStatus.Member],
        failed: Set<String>
    ) throws {
        let expected = Set(members.keys)
        guard order.count == expected.count, Set(order) == expected,
            Set(observations.keys) == expected, failed.isSubset(of: expected),
            observations.allSatisfy({ $0.key == $0.value.target.name })
        else { throw Problem("Incomplete resource observation") }
    }
}

package enum ResourceKey: Hashable, Sendable {
    case network(TransactionID)
    case container(TransactionID, CandidateMember)
    case allocation(TransactionID, CandidateMember)
    case disk(TransactionID, CandidateMember)
    case project(TransactionID)
}


extension CandidateSnapshot {
    /// Creation reserves the disk UID and its immutable input at admission.
    /// Unpacking requires neither an IP nor an attachment.
    package var stagingKeys: [ResourceKey] {
        guard decision == .open, !intent.needsImages, intent.action == .up, status.prepared == nil,
            request.needsNetwork, missingDeclarations.isEmpty
        else {
            return []
        }
        return intent.order.compactMap { name in
            guard intent.members[name]?.demand == .create, let member = status.members[name] else {
                return nil
            }
            return .disk(request.id, member.target)
        }
    }

    /// A scan describes every owner, including owners waiting for a child.
    /// Order breaks ties between peers and never grants a mutation.
    package var keys: [ResourceKey] {
        let id = request.id
        let names = replacingGuests ? Array(intent.order.reversed()) : intent.order
        let members = names.compactMap { status.members[$0]?.target }
        return [.network(id)]
            + members.flatMap { owner -> [ResourceKey] in
                [.container(id, owner), .allocation(id, owner), .disk(id, owner)]
            } + [.project(id)]
    }

    /// Once all NIC declarations are present, each owner progresses on
    /// its own key. Only the project decision joins the entire inventory.
    package var participantKeys: [ResourceKey] {
        guard intent.action == .up, decision == .open, !intent.needsImages,
            missingDeclarations.isEmpty
        else { return [] }
        let active = keys.filter { key in
            switch key {
            case .container(_, let member), .disk(_, let member), .allocation(_, let member):
                guard let spec = intent.members[member.name], let state = status.members[member.name] else {
                    return false
                }
                return spec.demand.starts && pending(state, spec)
            case .network, .project: return false
            }
        }
        return active.count > 3 ? active : []
    }

    package enum WorkState {
        case ready
        case waiting(Set<ResourceKey>)
        case complete
    }

    package func workState(of key: ResourceKey, staged: Bool) throws -> WorkState {
        guard decision == .open else { throw Problem("Candidate is closed") }
        if case .network = key { return status.prepared == nil ? .ready : .complete }
        let target: CandidateMember
        switch key {
        case .container(_, let member), .allocation(_, let member), .disk(_, let member):
            target = member
        case .network, .project: throw Problem("Not a member")
        }
        guard let member = status.members[target.name], member.target == target,
            let spec = intent.members[target.name]
        else { throw Problem("Member changed") }
        guard pending(member, spec) else { return .complete }
        if status.prepared == nil {
            if !staged, stagingKeys.contains(key) { return .ready }
            return .waiting([.network(request.id)])
        }
        switch readiness(of: key) {
        case .ready: return .ready
        case .waiting(let inputs): return .waiting(inputs)
        case .complete:
            // Disk completion can enable attachment without a container write.
            // Subscribe to every other writer of this member's status.
            let writers: Set<ResourceKey> = [
                .container(request.id, target), .allocation(request.id, target), .disk(request.id, target),
            ]
            return .waiting(writers.subtracting([key]))
        case .invalid: throw Problem("Invalid member observation")
        }
    }


    /// Each participant can fence its own generation after network
    /// preparation. Only physical retirement waits for dependents.
    package var removalKeys: [ResourceKey] {
        guard intent.action == .down, status.prepared != nil else { return [] }
        return keys.filter { key in
            guard case .container(_, let target) = key else { return false }
            return intent.members[target.name]?.demand == .remove
                && status.members[target.name]?.stopped == false
        }
    }

    package func removalBlockers(for key: ResourceKey) throws -> Set<ResourceKey> {
        guard removalKeys.contains(key) else { throw Problem("Unknown removal owner") }
        switch readiness(of: key) {
        case .ready: return []
        case .waiting(let needed): return needed
        case .complete, .invalid: throw Problem("Removal no longer active")
        }
    }

    package func stillAuthorizes(_ key: ResourceKey, observed: Self) -> Bool {
        if intent.action == .down { return stillAuthorizesRemoval(key, observed: observed) }
        guard intent.action == .up, intent == observed.intent, request == observed.request,
            status.prepared != nil, status.prepared == observed.status.prepared,
            status.revision >= observed.status.revision,
            status.members.keys == observed.status.members.keys,
            enables(key), observed.enables(key)
        else { return false }

        let target: CandidateMember
        switch key {
        case .container(_, let member), .allocation(_, let member), .disk(_, let member): target = member
        case .network, .project: return false
        }
        guard status.members[target.name] == observed.status.members[target.name] else { return false }
        // A dependency is read at VM dispatch. It can progress independently
        // while the caller is still preparing storage or an attachment.
        let readsDependencies = observed.status.members[target.name]?.attachment != nil
        let dependencies = Set(intent.members[target.name]?.boot?.spec.dependsOn ?? [])
        return status.members.allSatisfy { name, member in
            guard let prior = observed.status.members[name], prior.target == member.target else {
                return false
            }
            return !readsDependencies || !dependencies.contains(name) || prior == member
        }
    }

    private func stillAuthorizesRemoval(_ key: ResourceKey, observed: Self) -> Bool {
        guard case .container(_, let target) = key, intent.action == .down,
            intent.members[target.name]?.demand == .remove, intent == observed.intent,
            request == observed.request, status.prepared == observed.status.prepared,
            status.revision >= observed.status.revision,
            status.members.keys == observed.status.members.keys,
            enables(key), observed.enables(key)
        else { return false }

        return status.members.allSatisfy { name, member in
            guard let prior = observed.status.members[name], prior.target == member.target else {
                return false
            }
            let depends =
                observed.status.members[target.name]?.fenced == true
                && intent.members[name]?.boot?.spec.dependsOn.contains(target.name) == true
            return name != target.name && !depends || prior == member
        }
    }


    private var missingDeclarations: Set<ResourceKey> {
        outstanding { _, spec, member in
            spec.needsNetworkGrant && !member.allocationRequested && !member.allocated
        }
    }

    private var replacingGuests: Bool {
        intent.members.contains { name, spec in
            guard spec.demand == .replace, let member = status.members[name] else { return false }
            return !member.replaced && member.failure == nil
        }
    }

    private func pending(_ member: CandidateStatus.Member, _ spec: ProjectIntent.Member) -> Bool {
        // This candidate may publish its other members. The undispatched
        // restart remains pending under its original command head.
        if member.waitingDependencies != nil { return false }
        if member.failure != nil { return member.needsSettlement }
        switch spec.demand {
        case .preserve: return false
        case .remove: return !member.stopped
        case .create, .launch, .replace: return !member.resident
        }
    }


    private func outstanding(
        _ include: (String, ProjectIntent.Member, CandidateStatus.Member) -> Bool
    ) -> Set<ResourceKey> {
        var required = Set<ResourceKey>()
        for (name, spec) in intent.members {
            guard let observed = status.members[name], include(name, spec, observed) else { continue }
            required.insert(.container(request.id, observed.target))
        }
        return required
    }

    package var canDecide: Bool { !intent.needsImages && enables(.project(request.id)) }

    /// The store and each owner use the same admission predicate. The
    /// diagnostic graph below consumes its reasons, never the reverse.
    package func enables(_ key: ResourceKey) -> Bool {
        readiness(of: key) == .ready
    }

    enum Readiness: Equatable {
        case ready, complete, invalid
        case waiting(Set<ResourceKey>)

        static func requiring(_ keys: Set<ResourceKey>) -> Self {
            keys.isEmpty ? .ready : .waiting(keys)
        }
    }

    func readiness(of key: ResourceKey) -> Readiness {
        guard decision == .open else { return .invalid }
        if intent.needsImages {
            return key == .project(request.id) ? .ready : .waiting([.project(request.id)])
        }
        switch key {
        case .network(let id):
            guard id == request.id else { return .invalid }
            return status.prepared == nil ? .requiring(missingDeclarations) : .complete

        case .project(let id):
            guard id == request.id, Set(status.members.keys) == Set(intent.members.keys) else {
                return .invalid
            }
            var needed = outstanding { _, spec, member in pending(member, spec) }
            if status.prepared == nil { needed.insert(.network(id)) }
            return .requiring(needed)

        case .disk(let id, let target):
            guard id == request.id, let member = status.members[target.name], member.target == target else {
                return .invalid
            }
            if stagingKeys.contains(key) { return .ready }
            return member.failure == nil && member.disk != nil ? .ready : .complete

        case .allocation(let id, let target):
            guard id == request.id, let member = status.members[target.name], member.target == target else {
                return .invalid
            }
            guard member.failure == nil, member.allocationRequested || member.requiresAttachment else {
                return .complete
            }
            return status.prepared == nil ? .waiting([.network(id)]) : .ready

        case .container(let id, let target):
            guard id == request.id, let member = status.members[target.name],
                member.target == target, let spec = intent.members[target.name]
            else { return .invalid }
            guard pending(member, spec) else { return .complete }
            if status.prepared == nil {
                return missingDeclarations.contains(key) ? .ready : .waiting([.network(id)])
            }
            if member.needsSettlement { return .ready }

            var needed = Set<ResourceKey>()
            if member.disk != nil { needed.insert(.disk(id, target)) }
            if member.allocationRequested || member.requiresAttachment {
                needed.insert(.allocation(id, target))
            }
            if replacingGuests {
                let retiring = spec.demand == .replace && !member.replaced
                needed.formUnion(
                    outstanding { _, peer, dependent in
                        peer.demand == .replace && !dependent.replaced && dependent.failure == nil
                            && (!retiring || peer.boot?.spec.dependsOn.contains(target.name) == true)
                    }
                )
            } else if spec.demand == .remove {
                guard member.fenced else { return .ready }
                needed.formUnion(
                    outstanding { _, peer, other in
                        guard peer.demand == .remove, !other.stopped else { return false }
                        return !other.fenced || peer.boot?.spec.dependsOn.contains(target.name) == true
                    }
                )
            } else if intent.action != .up || member.attachment != nil {
                let names = Set(spec.boot?.spec.dependsOn ?? [])
                needed.formUnion(
                    outstanding { name, peer, observed in
                        names.contains(name) && pending(observed, peer)
                    }
                )
            }
            return .requiring(needed)
        }
    }
}


extension ResourceKey {
    package var participant: CandidateMember? {
        switch self {
        case .container(_, let member), .allocation(_, let member), .disk(_, let member): member
        case .network, .project: nil
        }
    }
}
