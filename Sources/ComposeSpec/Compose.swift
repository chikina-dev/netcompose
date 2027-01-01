import Domain
import Foundation
import SpecRules
import Yams

public enum Compose {
    public static func load(
        file: URL,
        project: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ProjectSpec {
        let folder = file.standardizedFileURL.deletingLastPathComponent()
        let variables = try Variables.load(
            from: folder.appendingPathComponent(".env"),
            environment: environment
        )
        let source = try String(contentsOf: file, encoding: .utf8)

        do {
            return try parse(
                source,
                environment: variables,
                project: project,
                fallback: folder.lastPathComponent.lowercased(),
                base: folder
            )
        } catch {
            throw Problem("\(file.path):\(error)")
        }
    }


    public static func parse(
        _ source: String,
        environment: [String: String] = [:],
        project: String? = nil,
        fallback: String = "default",
        base: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) throws -> ProjectSpec {
        let document = try YAMLValue(yaml: source, variables: Variables(values: environment))
        let fields = try document.fields(ProjectKey.self)

        let name = try project ?? environment["COMPOSE_PROJECT_NAME"] ?? fields[.name]?.string() ?? fallback
        guard valid(name) else { throw Problem("Invalid project name: \(name)") }

        guard let section = fields[.services] else { throw Problem("Missing services") }
        let services = try section.members()
        guard !services.isEmpty else { throw Problem("No services") }

        let networks = try NetworkDefinitions(fields[.networks])
        var specs = [String: Spec]()
        var sources = [String: ImageSource]()

        for (id, node) in services.sorted(by: { $0.key < $1.key }) {
            guard valid(id) else { throw Problem("Invalid service name: \(id)") }

            do {
                let service = try ServiceDefinition(
                    node,
                    defaultImage: "\(name)-\(id):latest",
                    base: base,
                    networks: networks
                )
                specs[id] = service.spec
                if service.source != ImageSource() { sources[id] = service.source }
            } catch {
                throw Problem("\(node.location): services.\(id): \(error)")
            }
        }


        let attached = Set(specs.values.flatMap { $0.networks.map(\.network.name) })
        let unused = networks.definitions.values.filter { $0.subnet != nil && !attached.contains($0.name) }
        let result = ProjectSpec(name: name, services: specs, sources: sources, unattachedNetworks: unused)
        _ = try result.order()
        try result.validatePublishedPorts()
        try ImagePlan.validate(result)
        try NetworkRules.validate(result, definitions: Array(networks.definitions.values))

        return result
    }

    private static func valid(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil
    }


    public static func render(_ project: ProjectSpec) throws -> String {
        var networks = [String: Any]()
        var services = [String: Any]()

        for network in project.unattachedNetworks ?? [] {
            networks[network.name] = NetworkDefinitions.render(network)
        }
        for (id, spec) in project.services {
            services[id] = ServiceDefinition.render(spec, source: project.sources[id])

            for link in spec.networks {
                networks[link.network.name] = NetworkDefinitions.render(link.network)
            }
        }

        let fields: [ProjectKey: Any] = [.name: project.name, .services: services, .networks: networks]
        return try Yams.dump(object: fields.yaml, allowUnicode: true, sortKeys: true)
            .replacingOccurrences(of: "$", with: "$$")
    }
}
