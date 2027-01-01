/// A network name is local to a project. An omitted subnet is chosen by the host.
public struct NetworkConfig: Equatable, Codable, Sendable {
    public let name: String
    public let subnet: String?
    public let internalOnly: Bool

    public init(name: String, subnet: String? = nil, internalOnly: Bool = false) {
        self.name = name
        self.subnet = subnet
        self.internalOnly = internalOnly
    }
}


/// Only the request is persisted. Allocated addresses and host device names are observations.
public struct Attachment: Equatable, Codable, Sendable {
    public let network: NetworkConfig
    public let ip: String?
    public let mac: String?

    public init(_ network: NetworkConfig, ip: String? = nil, mac: String? = nil) {
        self.network = network
        self.ip = ip
        self.mac = mac
    }
}


/// The guest's default route uses eth0. Keep declaration order within
/// each group, with externally connected interfaces first.
package func nicOrder(_ requests: [Attachment]) -> [Attachment] {
    requests.sorted { !$0.network.internalOnly && $1.network.internalOnly }
}


public struct Owner: Hashable, Codable, Sendable {
    // Project names are nonempty. This lookup key has no entry in the project inventory.
    package static let builder = Owner(project: "", service: "buildkitd")

    public let project: String
    public let service: String

    public init(project: String, service: String) {
        self.project = project
        self.service = service
    }
}


/// Overrides are construction inputs for isolated journal fixtures only.
/// No package initializer, decoding or producer is available to a runtime.
package struct RetryOverride: Sendable {
    package let project: String?
}


/// Declarations survive restart. Leases and automatically selected subnets do not.
package struct NetworkReservations: Codable, Equatable, Sendable {
    package let services: [String: [String: String]]
    package let subnets: [String: String]

    package var isEmpty: Bool { services.isEmpty && subnets.isEmpty }

    package init(_ specs: [String: Spec] = [:], unattached: [NetworkConfig] = []) {
        var ranges = [String: String]()
        // An automatic attachment contributes no fixed range. It cannot
        // withdraw a declaration carried by another owner of this network.
        let attached = specs.values.flatMap { $0.networks.map(\.network) }
        for network in unattached + attached {
            if let subnet = network.subnet { ranges[network.name] = subnet }
        }
        subnets = ranges

        services = specs.compactMapValues { spec in
            var addresses = [String: String]()
            for link in spec.networks {
                if let ip = link.ip { addresses[link.network.name] = ip }
            }
            return addresses.isEmpty ? nil : addresses
        }
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        services = try fields.decode([String: [String: String]].self, forKey: .services)
        subnets = try fields.decodeIfPresent([String: String].self, forKey: .subnets) ?? [:]
    }

    package func reserved(excluding names: Set<String> = []) -> [String: Set<String>] {
        var result = [String: Set<String>]()
        for (name, links) in services where !names.contains(name) {
            for (network, ip) in links { result[network, default: []].insert(ip) }
        }
        return result
    }
}
