public struct BindMount: Codable, Equatable, Sendable {
    public let source: String
    public let target: String
    public let readOnly: Bool
    public let createHostPath: Bool

    public init(source: String, target: String, readOnly: Bool, createHostPath: Bool) {
        self.source = source
        self.target = target
        self.readOnly = readOnly
        self.createHostPath = createHostPath
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.utf8.elementsEqual(rhs.source.utf8)
            && lhs.target.utf8.elementsEqual(rhs.target.utf8)
            && lhs.readOnly == rhs.readOnly
            && lhs.createHostPath == rhs.createHostPath
    }

    func validate() throws {
        guard source.hasPrefix("/"), !source.contains("\0"),
            target.hasPrefix("/"), !target.contains("\0"), target != "/",
            !target.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Problem("Invalid bind mount: \(source) → \(target)") }

        guard !["/etc", "/etc/hosts", "/etc/resolv.conf"].contains(target) else {
            throw Problem("Mount conflicts with managed network files: \(target)")
        }
    }
}


public struct PublishedPort: Codable, Equatable, Sendable {
    public enum Transport: String, Codable, Sendable { case tcp, udp }

    public let published: UInt16
    public let target: UInt16
    public let transport: Transport

    public init(published: UInt16, target: UInt16, transport: Transport) {
        self.published = published
        self.target = target
        self.transport = transport
    }

    public var endpoint: String { "127.0.0.1:\(published)/\(transport.rawValue)" }
}


extension Spec {
    public func validateHostResources() throws {
        var targets = Set<String>()
        for mount in mounts {
            try mount.validate()
            guard targets.insert(mount.target).inserted else {
                throw Problem("Duplicate mount target: \(mount.target)")
            }
        }

        guard ports.isEmpty || !networks.isEmpty else {
            throw Problem("Cannot publish ports with network_mode: none")
        }

        var endpoints = Set<String>()
        for port in ports {
            guard port.published > 0, port.target > 0 else { throw Problem("Port must be in 1...65535") }
            guard endpoints.insert(port.endpoint).inserted else {
                throw Problem("Duplicate published port: \(port.endpoint)")
            }
        }
    }
}


extension ProjectSpec {
    public func validatePublishedPorts() throws {
        var owners = [String: String]()

        for (name, service) in services.sorted(by: { $0.key < $1.key }) {
            for port in service.ports {
                if let previous = owners[port.endpoint] {
                    throw Problem("\(port.endpoint) is published by both \(previous) and \(name)")
                }
                owners[port.endpoint] = name
            }
        }
    }
}
