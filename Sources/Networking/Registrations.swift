import Domain
import Foundation
import NetworkAPI

/// The membership of a project and the occupancy of an address pool have different lifetimes.
struct Registrations {
    private(set) var entries: [Owner: NetworkRegistration] = [:]

    mutating func add(
        _ declaration: Declaration,
        project: String,
        instance: InstanceID,
        transaction: TransactionID? = nil
    ) throws {
        for (service, id) in declaration.containers ?? [:] {
            guard let links = declaration.connections[service], !links.isEmpty else { continue }
            let owner = Owner(project: project, service: service)
            let identity = NetworkOwner.container(declaration.id, id)
            let names = Set(links.map(\.network.name))
            let networks = declaration.networks.filter { names.contains($0.key) }
            if let registered = entries[owner] {
                guard registered.identity == identity, registered.requests == links,
                    registered.networks == networks,
                    registered.transaction == nil || registered.transaction == transaction
                else { throw Problem("Network owner changed: \(project)/\(service)") }
                continue
            }
            entries[owner] = NetworkRegistration(
                owner: owner,
                identity: identity,
                requests: links,
                instance: instance,
                transaction: transaction
            )
            entries[owner]?.networks = networks
        }
    }

    mutating func registerBuilder(_ change: BuilderRegistration, instance: InstanceID) throws {
        guard entries[.builder] == nil else { throw Problem("Builder already registered") }
        entries[.builder] = NetworkRegistration(
            owner: .builder,
            identity: .builder(change.id),
            requests: [change.link],
            instance: instance
        )
    }

    mutating func unregisterBuilder() {
        entries[.builder] = nil
    }


    mutating func resolve(_ change: NetworkChange, commit: Bool) {
        for (owner, entry) in entries where owner.project == change.project {
            if entry.transaction == change.id {
                if commit { entries[owner]?.transaction = nil } else { entries[owner] = nil }
            } else if commit, case .container(let project, let id) = entry.identity,
                let desired = change.desired, desired.id == project,
                change.retireProject || desired.containers?[owner.service] != id
            {
                entries[owner] = nil
            }
        }
    }

    func verifyRetirement(_ project: String, owner: ProjectID?) throws {
        for (key, entry) in entries where key.project == project {
            guard case .container(let id, _) = entry.identity, id == owner, entry.transaction == nil else {
                throw Problem("Network registration changed: \(project)")
            }
        }
    }

    mutating func retire(_ project: String) {
        entries = entries.filter { $0.key.project != project }
    }

    func validateReuse(_ lease: Lease, requests: [Attachment]) throws {
        guard lease.requests == requests else { throw Problem("Network change requires recreation") }
        guard let current = entries[lease.owner] else {
            guard lease.registration == nil else { throw Problem("Unregistered network allocation") }
            return
        }
        guard current.accepts(lease) else { throw Problem("Expired network allocation") }
    }

    func validate(_ expected: NetworkRegistration) throws {
        guard let current = entries[expected.owner],
            current.identity == expected.identity, current.generation == expected.generation,
            current.instance == expected.instance, current.requests == expected.requests,
            current.networks == expected.networks, current.transfer == expected.transfer,
            current.transaction == nil
        else { throw Problem("Expired network ownership for \(expected.owner.service)") }
    }

    mutating func advance(_ expected: NetworkRegistration, operation: UUID) throws -> NetworkRegistration {
        let owner = expected.owner
        if let current = entries[owner], current.identity == expected.identity,
            current.transfer == operation, current.instance == expected.instance
        {
            return current
        }

        try validate(expected)
        var updated = expected
        updated.transaction = nil
        updated.generation = Generation()
        updated.transfer = operation
        entries[owner] = updated
        return updated
    }

    mutating func released(_ lease: Lease) {
        guard let prior = lease.registration, entries[lease.owner]?.generation == prior.generation else {
            return
        }
        entries[lease.owner]?.generation = Generation()
        entries[lease.owner]?.transfer = nil
    }
}
