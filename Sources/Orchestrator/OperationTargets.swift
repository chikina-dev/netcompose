import Domain
import Foundation
@_spi(Orchestration) import Lifecycle

/// Only the command boundary interprets an empty selection as the whole project.
struct ServiceSelection: Equatable, Sendable {
    private let selected: Set<String>?

    init(_ names: Set<String>) {
        selected = names.isEmpty ? nil : names
    }

    func resolve(in names: Set<String>) -> Set<String> { selected ?? names }
}


/// Preserve every requested name, including owners with no controller.
/// Mapping may change a decision but cannot silently drop an input.
struct TargetSet<Value: Sendable>: Sendable {
    let entries: [String: Value]

    private init(_ entries: [String: Value]) { self.entries = entries }

    init(
        _ selection: ServiceSelection,
        membership: ProjectMembership?,
        observed: Set<String>
    ) where Value == ServiceBinding {
        let known = Set(membership?.services.keys.map { $0 } ?? []).union(observed)
        let names = selection.resolve(in: known)
        self.init(Dictionary(uniqueKeysWithValues: names.map { ($0, membership?[$0] ?? .vacant) }))
    }

    init(planned: [String], members: [String: Controller]) throws where Value == UUID {
        var owners = [String: UUID]()
        for name in planned {
            guard let member = members[name], owners[name] == nil else {
                throw Problem("Missing or duplicate operation target: \(name)")
            }
            owners[name] = member.identity
        }
        self.init(owners)
    }

    func map<Output>(_ transform: (String, Value) throws -> Output) rethrows -> TargetSet<Output> {
        var result = [String: Output]()
        for (name, value) in entries {
            result.updateValue(try transform(name, value), forKey: name)
        }
        return TargetSet<Output>(result)
    }

    /// Compare against the inventory before taking any irreversible step.
    /// A vacant slot may already have been cleaned up by an earlier operation.
    func requireAssignedOwners(in current: [String: Observation], planned: Set<String>) throws
    where Value == ServiceBinding {
        for (name, binding) in entries {
            guard case .assigned(let expected) = binding else { continue }
            guard planned.contains(name), current[name]?.prior?.id == expected else {
                throw Problem("Missing or replaced operation target: \(name)")
            }
        }
    }

    func verify(_ statuses: [ContainerStatus], expecting identity: (Value) -> UUID?) throws {
        var remaining = entries.compactMapValues(identity)
        for status in statuses {
            guard remaining.removeValue(forKey: status.service) == status.identity else {
                throw Problem("Unexpected or stale result: \(status.service)")
            }
        }
        guard remaining.isEmpty else {
            throw Problem("Missing results: " + remaining.keys.sorted().joined(separator: ", "))
        }
    }
}


struct StopPlan: Sendable {
    enum Target: Sendable {
        case stop(Controller)
        case satisfied
        case withdrawing(TransactionID, ContainerID)
        case pending(ContainerID?)
    }

    let targets: TargetSet<Target>
    let unavailable: VerifiedStops?

    var controllers: [Controller] {
        targets.entries.values.compactMap {
            guard case .stop(let member) = $0 else { return nil }
            return member
        }.sorted { $0.owner.service < $1.owner.service }
    }

    var withdrawals: Set<String> {
        Set(
            targets.entries.compactMap { name, target in
                guard case .withdrawing = target else { return nil }
                return name
            }
        )
    }

    var unresolved: [String] {
        targets.entries.compactMap { name, target in
            guard case .pending = target else { return nil }
            return name
        }.sorted()
    }

    static func resolve(
        selection: ServiceSelection,
        original: ProjectMembership?,
        current: ProjectMembership?,
        members: [Controller],
        metadataUnavailable: Bool,
        interrupted: SavedStops? = nil
    ) async throws -> Self {
        if let original, let current, original.id != current.id {
            throw Problem("Stop project changed")
        }
        var live = [String: (controller: Controller, id: ContainerID)]()
        for member in members {
            guard let id = await member.containerID else { continue }
            guard live[member.owner.service] == nil else { throw Problem("Duplicate stop target") }
            live[member.owner.service] = (member, id)
        }

        let scope = TargetSet(selection, membership: original, observed: Set(live.keys))
        let targets = scope.map { name, expected -> Target in
            // The admitting transaction bound this stop to withdrawal,
            // even if its provisional VM has already disappeared.
            if case .reserved(let transaction, let id) = expected, interrupted?.members.contains(id) == true,
                current?[name].id == nil || current?[name] == expected
            {
                return .withdrawing(transaction, id)
            }
            guard let member = live[name] else {
                if metadataUnavailable { return .pending(nil) }
                switch current?[name] ?? .vacant {
                case .assigned(let id): return .pending(expected.id == id ? id : nil)
                case .reserved: return .pending(nil)
                case .vacant: return .satisfied
                }
            }

            if original != nil, expected.id != member.id { return .pending(nil) }
            if let current, current[name].id != member.id { return .pending(nil) }
            return .stop(member.controller)
        }
        let missing = targets.entries.compactMapValues { target -> ContainerID? in
            guard case .pending(let id) = target else { return nil }
            return id
        }
        let unavailable: VerifiedStops?
        if let current, !missing.isEmpty {
            unavailable = try VerifiedStops(targets: missing, membership: current)
        } else {
            unavailable = nil
        }
        return Self(targets: targets, unavailable: unavailable)
    }

    func verify(_ statuses: [ContainerStatus]) throws {
        try targets.verify(statuses) {
            guard case .stop(let member) = $0 else { return nil }
            return member.identity
        }
    }
}
