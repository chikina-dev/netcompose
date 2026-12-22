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


public struct Owner: Hashable, Sendable {
    public let project: String
    public let service: String

    public init(project: String, service: String) {
        self.project = project
        self.service = service
    }
}
