import Domain
import Foundation

/// A strong reference holds a host network reservation. The adapter releases it on deinit.
public protocol NetworkSegment: AnyObject, Sendable {
    var subnet: String { get }
}

public struct Link: Sendable {
    public let network: String
    public let guest: String
    public let ip: String
    public let mac: String
    public let gateway: String
    public let prefix: Int
}


/// Backend handles are borrowed only for VM launch. Neither a diagnostic
/// snapshot nor a stale lease should extend the actual vmnet reservation.
public struct BoundLink: Sendable {
    public let owner: Owner
    public let link: Link
    public let segment: any NetworkSegment
}

public struct Lease: Sendable {
    public let id: UUID
    public let owner: Owner
    public let links: [Link]
    fileprivate let requests: [Attachment]
}


private struct Key: Hashable {
    let project: String
    let network: String
}

private struct SegmentState {
    let config: NetworkConfig
    let handle: any NetworkSegment
    var pool: AddressPool
}


public actor NetworkManager {
    private let open: @Sendable (NetworkConfig) throws -> any NetworkSegment

    private var networks: [Key: SegmentState] = [:]
    private var leases: [Owner: Lease] = [:]

    public init(open: @escaping @Sendable (NetworkConfig) throws -> any NetworkSegment) {
        self.open = open
    }


    /// No suspension during admission: validate and allocate on a private copy.
    /// An error cannot publish a partially allocated set of links.
    public func reserve(
        _ requests: [Owner: [Attachment]],
        excluding: [String: Set<String>] = [:]
    ) throws -> [Owner: Lease] {
        let fresh = try requests.filter { owner, list in
            guard let existing = leases[owner] else { return true }
            guard existing.requests == list else { throw Problem("Network change requires recreation") }
            return false
        }

        var draft = ReservationDraft(networks: networks)
        do {
            try draft.provision(fresh, open: open)
            let created = try draft.allocate(fresh, excluding: excluding)

            networks = draft.networks
            leases.merge(created) { original, _ in original }
            return leases.filter { requests[$0.key] != nil }
        } catch {
            draft.discard()
            throw error
        }
    }

    public func bind(_ lease: Lease) throws -> [BoundLink] {
        guard leases[lease.owner]?.id == lease.id else { throw Problem("Expired network lease") }

        return try lease.links.map { link in
            let key = Key(project: lease.owner.project, network: link.network)
            guard let segment = networks[key] else { throw Problem("Network unavailable: \(link.network)") }
            return BoundLink(owner: lease.owner, link: link, segment: segment.handle)
        }
    }

    public func release(_ lease: Lease) {
        guard leases[lease.owner]?.id == lease.id else { return }
        leases.removeValue(forKey: lease.owner)

        for link in lease.links.reversed() {
            let key = Key(project: lease.owner.project, network: link.network)
            networks[key]?.pool.release(lease.owner)
            if networks[key]?.pool.isEmpty == true { networks.removeValue(forKey: key) }
        }
    }
}


/// Isolates host reservations and tentative pool mutations until every
/// attachment has an address. Rollback never drops a pre-existing handle.
private struct ReservationDraft {
    var networks: [Key: SegmentState]
    private var opened = [Key]()

    init(networks: [Key: SegmentState]) { self.networks = networks }


    mutating func provision(
        _ requests: [Owner: [Attachment]],
        open: (NetworkConfig) throws -> any NetworkSegment
    ) throws {
        let owners = requests.keys.sorted { ($0.project, $0.service) < ($1.project, $1.service) }

        for owner in owners {
            var seen = Set<String>()
            for request in requests[owner] ?? [] {
                let spec = request.network
                try validateAttachment(request)
                guard seen.insert(spec.name).inserted else { throw Problem("Repeated network: \(spec.name)") }

                let key = Key(project: owner.project, network: spec.name)
                try provision(key, config: spec, open: open)
            }
        }
    }

    private mutating func provision(
        _ key: Key,
        config: NetworkConfig,
        open: (NetworkConfig) throws -> any NetworkSegment
    ) throws {
        if let existing = networks[key] {
            guard existing.config == config else {
                throw Problem("Conflicting definitions for \(config.name)")
            }
            return
        }

        if let cidr = config.subnet { _ = try AddressPool.parse(cidr) }
        let handle = try open(config)
        let pool = try AddressPool(handle.subnet)
        guard config.subnet == nil || config.subnet == handle.subnet else {
            throw Problem("Host returned a different subnet for \(config.name)")
        }

        if let conflict = networks.first(where: { pool.overlaps($0.value.pool) }) {
            throw Problem("\(handle.subnet) overlaps \(conflict.key.project)/\(conflict.key.network)")
        }

        networks[key] = SegmentState(config: config, handle: handle, pool: pool)
        opened.append(key)
    }

    mutating func discard() {
        for key in opened.reversed() { networks.removeValue(forKey: key) }
    }


    mutating func allocate(
        _ requests: [Owner: [Attachment]],
        excluding: [String: Set<String>]
    ) throws -> [Owner: Lease] {
        var links = [Owner: [(index: Int, link: Link)]]()
        for item in orderedAttachments(requests) {
            let key = Key(project: item.owner.project, network: item.request.network.name)
            guard let range = networks[key]?.pool.range,
                let address = try networks[key]?.pool.allocate(
                    item.request,
                    owner: item.owner,
                    excluding: excluding[key.network] ?? []
                )
            else {
                throw Problem("Missing pool for \(key.network)")
            }

            let link = Link(
                network: key.network,
                guest: "eth\(item.index)",
                ip: address.ip,
                mac: address.mac,
                gateway: range.gateway.description,
                prefix: Int(range.prefix.length)
            )
            links[item.owner, default: []].append((item.index, link))
        }

        var result = [Owner: Lease]()
        for (owner, list) in requests {
            let ordered = (links[owner] ?? []).sorted { $0.index < $1.index }.map(\.link)
            result[owner] = Lease(id: UUID(), owner: owner, links: ordered, requests: list)
        }

        return result
    }
}


private func validateNetworkName(_ name: String) throws {
    guard name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}/) != nil else {
        throw Problem("Invalid network name: \(name)")
    }
}

private func validateAttachment(_ request: Attachment) throws {
    let name = request.network.name
    try validateNetworkName(name)
    if request.ip != nil && request.network.subnet == nil {
        throw Problem("Fixed IPv4 requires an explicit subnet for \(name)")
    }
}


private func nicOrder(_ list: [Attachment]) -> [Attachment] {
    list.sorted { !$0.network.internalOnly && $1.network.internalOnly }
}

/// Assign eth indices in guest order first. Address assignment order is
/// separate: fixed reservations must precede all dynamic allocations.
private func orderedAttachments(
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


extension NetworkManager {
    /// Static checks for config. Do not reserve any host resources.
    public nonisolated static func validate(_ project: ProjectSpec, definitions: [NetworkConfig]) throws {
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
