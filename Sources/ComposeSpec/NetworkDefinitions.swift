import Darwin
import Domain

struct NetworkDefinitions {
    let definitions: [String: NetworkConfig]

    init(_ section: YAMLValue?) throws {
        var result = ["default": NetworkConfig(name: "default")]

        for (name, node) in try section?.members() ?? [:] {
            let fields = try node.isNull ? [:] : node.fields(NetworkKey.self)
            result[name] = try NetworkConfig(
                name: name,
                subnet: fields[.ipam].map { try Self.subnet($0, network: name) },
                internalOnly: fields[.internal]?.boolean() ?? false
            )
        }

        definitions = result
    }

    private static func subnet(_ ipam: YAMLValue, network: String) throws -> String {
        let fields = try ipam.fields(IPAMKey.self)
        guard let ranges = fields[.config]?.items, ranges.count == 1,
            let subnet = try ranges[0].fields(RangeKey.self)[.subnet]
        else {
            throw Problem("networks.\(network).ipam.config needs exactly one IPv4 subnet")
        }

        return try subnet.string()
    }

    static func render(_ network: NetworkConfig) -> [String: Any] {
        var fields = [NetworkKey: Any]()
        if network.internalOnly { fields[.internal] = true }

        if let subnet = network.subnet {
            let range = [RangeKey.subnet: subnet].yaml
            fields[.ipam] = [IPAMKey.config: [range]].yaml
        }

        return fields.yaml
    }


    func connections(_ fields: ServiceFields) throws -> [Attachment] {
        if let mode = fields[.networkMode] {
            guard try mode.string() == "none", fields[.networks] == nil else {
                throw Problem("Only network_mode: none without networks is supported")
            }
            return []
        }

        var links = try Self.links(fields[.networks])
        if links.isEmpty { links["default"] = [:] }

        return try links.sorted { $0.key < $1.key }.map { name, options in
            guard let network = definitions[name] else { throw Problem("Undefined network \(name)") }
            return try Attachment(
                network,
                ip: options[.ip]?.string(),
                mac: options[.mac]?.string().lowercased()
            )
        }
    }

    private static func links(_ section: YAMLValue?) throws -> [String: [LinkKey: YAMLValue]] {
        guard let section else { return [:] }
        if let items = section.items {
            var links = [String: [LinkKey: YAMLValue]]()
            for item in items {
                let name = try item.string()
                guard links[name] == nil else { throw Problem("Duplicate network \(name)") }
                links[name] = [:]
            }
            return links
        }

        return try section.members().mapValues { try $0.isNull ? [:] : $0.fields(LinkKey.self) }
    }

    static func nameservers(_ node: YAMLValue?) throws -> [String] {
        guard let node else { return [] }

        return try (node.items ?? [node]).map { item in
            let ip = try item.string()
            var address = in_addr()
            guard inet_pton(AF_INET, ip, &address) == 1 else { throw Problem("Expected IPv4 nameserver") }
            return ip
        }
    }


    static func write(_ spec: Spec, to fields: inout ServiceOutput) {
        if !spec.dns.isEmpty { fields[.dns] = spec.dns }
        guard !spec.networks.isEmpty else {
            fields[.networkMode] = "none"
            return
        }

        var links = [String: [String: String]]()
        for link in spec.networks {
            var options = [LinkKey: String]()
            options[.ip] = link.ip
            options[.mac] = link.mac
            links[link.network.name] = options.yaml
        }

        fields[.networks] = links
    }
}
