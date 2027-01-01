/// A project name can be reused. Every admission refers to a particular
/// incarnation and the physical owners selected within it.
package struct ProjectMembership: Equatable, Sendable {
    package let id: ProjectID
    package private(set) var services: [String: ServiceBinding]

    package init(id: ProjectID, assigned: [String: ContainerID]) {
        self.id = id
        services = assigned.mapValues(ServiceBinding.assigned)
    }

    package subscript(name: String) -> ServiceBinding { services[name] ?? .vacant }

    package mutating func reserve(_ name: String, for operation: TransactionID, id: ContainerID) throws {
        guard !services.values.contains(where: { $0.id == id }) else {
            throw Problem("Duplicate container identity: \(name)")
        }
        var slot = self[name]
        try slot.reserve(id, for: operation)
        services[name] = slot
    }
}


package enum ServiceBinding: Equatable, Sendable {
    case vacant
    case reserved(TransactionID, ContainerID)
    case assigned(ContainerID)

    package var id: ContainerID? {
        switch self {
        case .vacant: nil
        case .reserved(_, let id), .assigned(let id): id
        }
    }

    package var phase: NameLifecycle {
        switch self {
        case .vacant: .vacant
        case .reserved: .reserved
        case .assigned: .assigned
        }
    }

    package mutating func reserve(_ id: ContainerID, for operation: TransactionID) throws {
        guard phase.decide(.reserve) == .perform(.reserve) else { throw Problem("Service name in use") }
        self = .reserved(operation, id)
    }

    package mutating func resolve(_ operation: TransactionID, id: ContainerID, commit: Bool) throws {
        let input: NameLifecycle.Input =
            self == .reserved(operation, id) ? (commit ? .commit : .abort) : .stale
        switch phase.decide(input) {
        case .perform(.assign): self = .assigned(id)
        case .perform(.cancel): self = .vacant
        default: throw Problem("Stale creation reservation")
        }
    }

    package mutating func release(_ id: ContainerID) throws {
        let input: NameLifecycle.Input = self.id == id ? .release : .stale
        guard phase.decide(input) == .perform(.release) else { throw Problem("Stale service removal") }
        self = .vacant
    }
}


package enum NameLifecycle: String, CaseIterable, Sendable {
    case vacant, reserved, assigned

    package enum Input: String, CaseIterable, Sendable {
        case reserve, commit, abort, release, stale
    }
    package enum Effect: String, CaseIterable, Sendable { case reserve, assign, cancel, release }
    package enum Decision: Equatable {
        case reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.vacant, .reserve): .perform(.reserve)
        case (.reserved, .commit): .perform(.assign)
        case (.reserved, .abort): .perform(.cancel)
        case (.assigned, .release): .perform(.release)
        default: .reject
        }
    }
}
