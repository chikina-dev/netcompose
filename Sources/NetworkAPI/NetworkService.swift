import CaseKinds
import Domain
import Foundation

public struct Link: Codable, Equatable, Sendable {
    public let id: LeaseID
    public let generation: Generation
    public let network: String
    public let guest: String
    public let ip: String
    public let mac: String
    public let gateway: String
    public let prefix: Int

    package init(
        generation: Generation,
        network: String,
        guest: String,
        ip: String,
        mac: String,
        gateway: String,
        prefix: Int
    ) {
        self.id = LeaseID()
        self.generation = generation
        self.network = network
        self.guest = guest
        self.ip = ip
        self.mac = mac
        self.gateway = gateway
        self.prefix = prefix
    }
}


public struct Lease: Codable, Equatable, Sendable {
    public let instance: InstanceID
    public let id: UUID
    public let owner: Owner
    public let links: [Link]
    package let requests: [Attachment]
    package var registration: NetworkRegistration?

    package init(instance: InstanceID, owner: Owner, links: [Link], requests: [Attachment]) {
        self.instance = instance
        id = UUID()
        self.owner = owner
        self.links = links
        self.requests = requests
    }
}


/// One VM incarnation can use a lease at a time. A restart keeps the
/// allocation but must never reuse its attachment identity.
public struct NetworkBinding: Codable, Sendable, Equatable {
    public let lease: Lease
    public let id: UUID

    package init(_ lease: Lease) {
        self.lease = lease
        id = UUID()
    }
}


package struct Declaration: Codable, Equatable, Sendable {
    package var id = ProjectID()
    package var revision: UInt64 = 0
    package var networks = [String: NetworkID]()
    package var connections = [String: [Attachment]]()
    package var containers: [String: ContainerID]?

    package init() {}

    package mutating func apply(
        _ change: NetworkChange,
        deleting: Set<String>,
        reservations: NetworkReservations?
    ) {
        declare(
            change.requests.reduce(into: [:]) { $0[$1.key.service] = $1.value },
            deleting: deleting,
            reservations: reservations
        )
    }

    package mutating func declare(
        _ desired: [String: [Attachment]],
        deleting: Set<String>,
        reservations: NetworkReservations?
    ) {
        connections = connections.filter { !$0.value.isEmpty }
        let previous = connections
        for (service, links) in desired where !links.isEmpty {
            connections[service] = links
        }
        for name in deleting { connections[name] = nil }
        guard connections != previous || reservations != nil else { return }

        revision += 1
        var names = Set(connections.values.joined().map(\.network.name))
        if let reservations { names.formUnion(reservations.subnets.keys) }
        for name in names where networks[name] == nil { networks[name] = NetworkID() }
    }
}


public struct NetworkChange: Codable, Equatable, Sendable {
    package let id: TransactionID
    package let project: String
    package private(set) var requests: [Owner: [Attachment]]

    package func planning(_ requirements: [Owner: [Attachment]]) -> Self {
        var planned = self
        planned.requests = requirements
        return planned
    }
    package let excluding: [String: Set<String>]
    package let subnets: Set<String>?
    package let removing: [Lease]
    package var retiringBindings: [Owner: NetworkBinding]?
    package let retireProject: Bool
    package var reservations: NetworkReservations?
    package var instance: InstanceID?
    package var order: RegistrationOrder?
    package var base: UInt64?
    package var desired: Declaration?

    package var needsNetwork: Bool {
        subnets != nil || requests.values.contains { !$0.isEmpty } || removing.contains { !$0.links.isEmpty }
            || desired?.revision != base
    }

    package init(
        id: TransactionID = TransactionID(),
        project: String,
        requests: [Owner: [Attachment]],
        excluding: [String: Set<String>] = [:],
        subnets: Set<String>? = nil,
        removing: [Lease] = [],
        retireProject: Bool = false
    ) {
        self.id = id
        self.project = project
        self.requests = requests
        self.excluding = excluding
        self.subnets = subnets
        self.removing = removing
        self.retireProject = retireProject
    }
}


public struct RestorationRequest: Codable, Sendable {
    package let owner: Owner
    package let links: [Attachment]
    package let reserved: [String: Set<String>]
    package var registration: NetworkRegistration?
    package let previous: [Link]

    package static func requests(
        _ projects: [ProjectSpec],
        reservations: [String: NetworkReservations],
        previous: [Owner: [Link]] = [:]
    ) -> [Self] {
        projects.sorted { $0.name < $1.name }.flatMap { project in
            let members = NetworkReservations(project.services)
            let declared = reservations[project.name]
            return project.services.sorted { $0.key < $1.key }.map { name, spec in
                let peers = members.reserved(excluding: [name])
                let unselected = declared?.reserved(excluding: [name]) ?? [:]
                return Self(
                    owner: Owner(project: project.name, service: name),
                    links: spec.networks,
                    reserved: peers.merging(unselected) { $0.union($1) },
                    previous: previous[Owner(project: project.name, service: name)] ?? []
                )
            }
        }
    }
}


@CaseKind
public enum NetworkCommand: Codable, Sendable {
    case inspect
    case handoff(SessionHandoff)
    case acknowledge(PendingAcknowledgement)
    case builder(BuilderRegistration)
    case define(NetworkDefinition)
    case acquire(NetworkAcquisition)
    case advance(NetworkRegistration, UUID, retiring: NetworkBinding? = nil)
    case cancelPrepare(PrepareTarget, RegistrationOrder)
    case retireRequests
    case prepare(NetworkChange)
    case commit(TransactionID)
    case claimAbort(TransactionID, InstanceID, ProjectID?, UUID)
    case abort(TransactionID)
    case attach(NetworkBinding)
    case activate(NetworkBinding)
    case detach(NetworkBinding)
    case release(Lease)
    case restore([RestorationRequest])
    case declare(String, Set<String>, retiring: ProjectID? = nil)
    case exclude(UUID, Set<String>?)
}

package struct HostUnavailable: Error, CustomStringConvertible {
    package let description: String
    package init(_ reason: String) { description = reason }
}

public struct NetworkSnapshot: Codable, Sendable {
    package let instance: InstanceID
    package var session = Generation()
    package var handoff: SessionHandoff?
    package var leases = [Owner: Lease]()
    package var bindings = [Owner: NetworkBinding]()

    package func isActive(_ binding: NetworkBinding) -> Bool {
        let owner = binding.lease.owner
        return binding.lease.instance == instance && leases[owner] == binding.lease
            && bindings[owner] == binding && names[owner] != nil
    }
    package var retryable = Set<Owner>()
    package var issues = [Owner: String]()
    package var conflicts = [Owner: TransactionID]()
    package var receipts = [TransactionID: NetworkReceipt]()
    package var registrations = [Owner: NetworkRegistration]()
    package var registrationNumbers = [RegistrationScope: UInt64]()
    package var transactions = [TransactionID: String]()
    package var preparations = [TransactionID: Preparation]()

    package struct Preparation: Codable, Sendable {
        package let project: ProjectID?
        package let claim: UUID?

        package init(project: ProjectID?, claim: UUID?) {
            self.project = project
            self.claim = claim
        }
    }
    package var provisional = [TransactionID: [Lease]]()
    package var declarations = [String: Declaration]()
    package var protectedSubnets = [String: Set<String>]()
    package var exclusions = [UUID: Set<String>]()
    package var sequence: UInt64 = 0
    package var names = [Owner: [String: String]]()

    package init(instance: InstanceID) { self.instance = instance }
}

public protocol NetworkObservation: Sendable {
    func readOnlySnapshot() async throws -> NetworkSnapshot
}

public protocol NetworkService: NetworkObservation {
    func establish(_ session: NetworkSession) async throws -> NetworkSession.Ready
    func reconnect() async throws -> NetworkSnapshot
    @_spi(NetworkDriver) @discardableResult
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot
}


extension NetworkService {
    package func inspect() async throws -> NetworkSnapshot {
        try await perform(.inspect)
    }

    package func exclude(_ id: UUID, ranges: Set<String>?) async throws {
        try await perform(.exclude(id, ranges))
    }

    public func establish(_ session: NetworkSession) async throws -> NetworkSession.Ready {
        try await session.establish(using: self) { try await self.perform($0) }
    }

    public func readOnlySnapshot() async throws -> NetworkSnapshot { try await perform(.inspect) }

    public func reconnect() async throws -> NetworkSnapshot { try await perform(.inspect) }
}
