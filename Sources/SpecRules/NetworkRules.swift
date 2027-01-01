import ContainerizationExtras
import Domain

private func validateNetworkName(_ name: String) throws {
    guard name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}/) != nil else {
        throw Problem("Invalid network name: \(name)")
    }
}

package func validateAttachment(_ request: Attachment) throws {
    let name = request.network.name
    try validateNetworkName(name)
    if request.ip != nil && request.network.subnet == nil {
        throw Problem("Fixed IPv4 requires an explicit subnet for \(name)")
    }
}


/// Assign eth indices in guest order first. Address assignment order is
/// separate: fixed reservations must precede all dynamic allocations.
package func orderedAttachments(
    _ requests: [Owner: [Attachment]]
) -> [(
    owner: Owner, index: Int, request: Attachment
)] {
    var result = [(owner: Owner, index: Int, request: Attachment)]()
    let owners = requests.keys.sorted { ($0.project, $0.service) < ($1.project, $1.service) }

    for owner in owners {
        for (index, request) in nicOrder(requests[owner] ?? []).enumerated() {
            result.append((owner, index, request))
        }
    }

    return result.sorted { $0.request.ip != nil && $1.request.ip == nil }
}


public enum NetworkRules {
    package static func validate(_ addresses: NetworkReservations) throws {
        var ranges = [String: AddressPool]()
        for (name, cidr) in addresses.subnets {
            try validateNetworkName(name)
            let pool = try AddressPool(cidr)
            guard !ranges.values.contains(where: { pool.overlaps($0) }) else {
                throw Problem("Overlapping subnet: \(cidr)")
            }
            ranges[name] = pool
        }
        var assigned = [String: Set<String>]()
        for (service, links) in addresses.services {
            guard service.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,62}/) != nil, !links.isEmpty else {
                throw Problem("Invalid fixed address owner")
            }
            for (network, ip) in links {
                try validateNetworkName(network)
                if let pool = ranges[network] {
                    let address = try IPv4Address(ip)
                    guard address > pool.range.gateway && address < pool.range.upper else {
                        throw Problem("Invalid reserved IP \(ip) on \(network)")
                    }
                }
                guard try IPv4Address(ip).description == ip,
                    assigned[network, default: []].insert(ip).inserted
                else { throw Problem("Invalid or duplicate fixed address") }
            }
        }
    }


    /// Static checks for config. Do not reserve any host resources.
    public static func validate(_ project: ProjectSpec, definitions: [NetworkConfig]) throws {
        var pools = [String: AddressPool]()
        for config in definitions.sorted(by: { $0.name < $1.name }) {
            try validateNetworkName(config.name)
            if let subnet = config.subnet {
                let pool = try AddressPool(subnet)
                guard !pools.values.contains(where: { $0.overlaps(pool) }) else {
                    throw Problem("Overlapping subnet: \(subnet)")
                }
                pools[config.name] = pool
            }
        }

        for config in definitions where config.subnet == nil {
            pools[config.name] = try AddressPool("10.0.0.0/8")
        }

        let requests = Dictionary(
            uniqueKeysWithValues: project.services.map { name, spec in
                (Owner(project: project.name, service: name), spec.networks)
            }
        )
        for item in orderedAttachments(requests) {
            try validateAttachment(item.request)
            _ = try pools[item.request.network.name]?.allocate(item.request, owner: item.owner)
        }
    }
}
