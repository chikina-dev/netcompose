import Domain
import NetworkAPI

/// One address per name, selected in the querying VM's interface order.
public struct ServiceNames: Sendable {
    private var members = [Owner: [Link]]()

    public init() {}

    public mutating func register(_ owner: Owner, links: [Link]) {
        members[owner] = links
    }

    public mutating func remove(_ owner: Owner) {
        members.removeValue(forKey: owner)
    }

    public func addresses(for owner: Owner) -> [String: String] {
        guard let local = members[owner] else { return [:] }

        var addresses = [String: String]()
        for (peer, links) in members where peer.project == owner.project && peer.service != "localhost" {
            for interface in local {
                if let shared = links.first(where: { $0.network == interface.network }) {
                    addresses[peer.service] = shared.ip
                    break
                }
            }
        }
        return addresses
    }
}
