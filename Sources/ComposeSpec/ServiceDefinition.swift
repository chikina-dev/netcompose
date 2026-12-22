import Domain
import Foundation

struct ServiceDefinition {
    let spec: Spec
    let source: ImageSource

    init(
        _ node: YAMLValue,
        defaultImage: String,
        base: URL,
        networks: NetworkDefinitions
    ) throws {
        let fields = try node.fields(ServiceKey.self)
        let image = try ImageDefinition(fields, defaultName: defaultImage, base: base)

        let command = try Self.arguments(fields[.command])
        let environment = try fields[.environment]?.bindings() ?? Bindings()

        spec = try Spec(
            image: image.name,
            command: command ?? [],
            restart: RestartPolicy(fields[.restart]?.string() ?? "no"),

            mounts: BindMount.read(fields[.volumes], base: base),
            ports: PublishedPort.read(fields[.ports]),
            networks: networks.connections(fields),
            dependsOn: Self.dependencies(fields[.dependsOn]),
            dns: NetworkDefinitions.nameservers(fields[.dns]),

            environment: environment.values,
            unset: Array(environment.unset),
            entrypoint: Self.arguments(fields[.entrypoint]),
            clearCommand: command?.isEmpty == true,
            useInit: fields[.useInit]?.boolean() ?? false,
            generatedTag: image.generated
        )
        try spec.validateHostResources()
        source = image.source
    }


    private static func arguments(_ node: YAMLValue?) throws -> [String]? {
        guard let node, !node.isNull else { return nil }
        if let items = node.items { return try items.map { try $0.string() } }
        return try words(node.string())
    }

    private static func dependencies(_ node: YAMLValue?) throws -> [String] {
        guard let node else { return [] }
        if let items = node.items {
            return try Array(Set(items.map { try $0.string() }))
        }

        let dependencies = try node.members()
        for item in dependencies.values {
            let fields = try item.fields(DependencyKey.self)
            guard try fields[.condition]?.string() == "service_started" else {
                throw Problem("Only depends_on.condition: service_started is supported")
            }
        }

        return Array(dependencies.keys)
    }


    static func render(_ spec: Spec, source: ImageSource?) -> [String: Any] {
        var fields = ServiceOutput()
        ImageDefinition.write(spec, source: source, to: &fields)
        NetworkDefinitions.write(spec, to: &fields)

        if !spec.mounts.isEmpty { fields[.volumes] = spec.mounts.map(\.yaml) }
        if !spec.ports.isEmpty { fields[.ports] = spec.ports.map(\.yaml) }

        if !spec.command.isEmpty || spec.clearCommand { fields[.command] = spec.command }
        fields[.entrypoint] = spec.entrypoint
        if spec.useInit { fields[.useInit] = true }
        if spec.restart != .no { fields[.restart] = spec.restart.text }
        if !spec.dependsOn.isEmpty { fields[.dependsOn] = spec.dependsOn }

        let environment = spec.environment.map { $0.key + "=" + $0.value } + spec.unset
        if !environment.isEmpty { fields[.environment] = environment.sorted() }

        return fields.yaml
    }
}
