import Domain
import Foundation

public enum NetworkOwner: Hashable, Codable, Sendable {
    case container(ProjectID, ContainerID)
    case builder(BuilderID)
}


public struct NetworkRegistration: Codable, Equatable, Sendable {
    package let owner: Owner
    package let identity: NetworkOwner
    package let requests: [Attachment]
    package let instance: InstanceID
    package var networks: [String: NetworkID]?
    package var generation = Generation()
    package var transaction: TransactionID?
    package var transfer: UUID?

    /// Committing a provisional registration preserves the original lease and binding.
    package func accepts(_ lease: Lease) -> Bool {
        guard lease.owner == owner, lease.instance == instance, lease.requests == requests,
            lease.links.count == requests.count, Set(lease.links.map(\.id)).count == requests.count,
            var issued = lease.registration
        else { return false }
        // The registration describes the request. Verify that its actual
        // interfaces satisfy the whole request before retaining the lease.
        for (index, request) in nicOrder(requests).enumerated() {
            let link = lease.links[index]
            guard link.network == request.network.name, link.guest == "eth\(index)",
                request.ip == nil || request.ip == link.ip,
                request.mac == nil
                    || request.mac?.replacingOccurrences(of: "-", with: ":").lowercased()
                        == link.mac.lowercased()
            else { return false }
        }
        if transaction == nil { issued.transaction = nil }
        return issued == self
    }

    package init(
        owner: Owner,
        identity: NetworkOwner,
        requests: [Attachment],
        instance: InstanceID,
        transaction: TransactionID? = nil
    ) {
        self.owner = owner
        self.identity = identity
        self.requests = requests
        self.instance = instance
        self.transaction = transaction
    }
}


public struct NetworkAcquisition: Codable, Sendable {
    package let registration: NetworkRegistration
    package let previous: [Link]
    package let excluding: [String: Set<String>]

    package init(
        registration: NetworkRegistration,
        previous: [Link] = [],
        excluding: [String: Set<String>] = [:]
    ) {
        self.registration = registration
        self.previous = previous
        self.excluding = excluding
    }
}


public struct NetworkDefinition: Codable, Sendable {
    package let project: String
    package var declaration: Declaration
    package let reservations: NetworkReservations

    package init(project: String, declaration: Declaration, reservations: NetworkReservations) {
        self.project = project
        self.declaration = declaration
        self.reservations = reservations
    }
}
