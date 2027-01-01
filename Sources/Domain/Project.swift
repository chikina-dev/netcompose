public struct ProjectSpec: Equatable, Sendable, Codable {
    public let name: String
    public let services: [String: Spec]
    public let sources: [String: ImageSource]

    public let unattachedNetworks: [NetworkConfig]?

    public init(
        name: String,
        services: [String: Spec],
        sources: [String: ImageSource] = [:],
        unattachedNetworks: [NetworkConfig] = []
    ) {
        self.unattachedNetworks =
            unattachedNetworks.isEmpty ? nil : unattachedNetworks.sorted { $0.name < $1.name }
        self.name = name
        self.services = services
        self.sources = sources
    }

    /// Stable topological order, including the dependencies of selected roots.
    public func order(roots: [String] = [], allowMissing: Bool = false) throws -> [String] {
        var emitted = Set<String>()
        var stack = [String]()
        var result = [String]()

        func visit(_ name: String) throws {
            if emitted.contains(name) { return }
            guard let service = services[name] else { throw Problem("Unknown service: \(name)") }

            if let index = stack.firstIndex(of: name) {
                throw Problem(
                    "Dependency cycle: " + (Array(stack[index...]) + [name]).joined(separator: " -> ")
                )
            }

            stack.append(name)
            for other in service.dependsOn where !allowMissing || services[other] != nil {
                try visit(other)
            }

            stack.removeLast()
            emitted.insert(name)
            result.append(name)
        }

        for id in roots.isEmpty ? services.keys.sorted() : roots.sorted() { try visit(id) }
        return result
    }
}


extension RestartPolicy {
    public var text: String {
        switch self {
        case .no: "no"
        case .always: "always"
        case .unlessStopped: "unless-stopped"
        case .onFailure(let n): n.map { "on-failure:\($0)" } ?? "on-failure"
        }
    }
}


extension Spec {
    public func differences(from old: Spec) -> [String] {
        var fields = [String]()

        if image != old.image || generatedTag != old.generatedTag { fields.append("image") }
        if !sameBytes(command, old.command) || clearCommand != old.clearCommand { fields.append("command") }
        if entrypoint != old.entrypoint || !sameBytes(entrypoint ?? [], old.entrypoint ?? []) {
            fields.append("entrypoint")
        }
        if !sameBytes(environment, old.environment) || !sameBytes(unset, old.unset) {
            fields.append("environment")
        }
        if dns != old.dns { fields.append("dns") }

        if useInit != old.useInit { fields.append("init") }
        if restart != old.restart { fields.append("restart") }
        if mounts != old.mounts { fields.append("volumes") }
        if ports != old.ports { fields.append("ports") }
        if networks != old.networks { fields.append("networks") }
        if dependsOn != old.dependsOn { fields.append("depends_on") }

        return fields
    }
}
