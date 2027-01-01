import Domain
import Foundation
import NetworkAPI

/// Persistent declarations outlive the VM and its host-side network segment.
/// Exclusions only last for the duration of the originating management session.
struct NetworkProjects {
    private(set) var declarations = [String: Declaration]()
    private var reservations = [String: NetworkReservations]()
    private(set) var subnets = [String: Set<String>]()
    private(set) var exclusions = [UUID: Set<String>]()

    mutating func exclude(_ ranges: Set<String>?, for id: UUID) {
        exclusions[id] = ranges
    }

    mutating func retainExclusions(_ live: Set<UUID>) {
        exclusions = exclusions.filter { live.contains($0.key) }
    }

    mutating func remember(_ ranges: Set<String>, for project: String) {
        subnets[project] = ranges.isEmpty ? nil : ranges
    }

    func reserved(replacing overrides: [String: Set<String>]) -> Set<String> {
        let combined = subnets.merging(overrides) { _, new in new }
        return Set(combined.values.joined()).union(exclusions.values.joined())
    }


    func validate(_ input: NetworkDefinition) throws {
        guard let prior = declarations[input.project] else { return }
        let next = input.declaration
        guard prior.id == next.id, prior.revision == next.revision,
            prior.networks == next.networks, prior.connections == next.connections,
            reservations[input.project].map({ $0 == input.reservations }) ?? true
        else { throw Problem("Conflicting network definition for \(input.project)") }
    }

    func validate(_ change: NetworkChange) throws {
        guard let desired = change.desired, let base = change.base else { return }
        guard desired.revision == base || (base < UInt64.max && desired.revision == base + 1),
            change.requests.allSatisfy({ desired.connections[$0.key.service, default: []] == $0.value })
        else { throw Problem("Invalid proposed network revision") }
        if let prior = declarations[change.project] {
            guard prior.id == desired.id, prior.revision == base else {
                throw Problem("Stale project identity or revision")
            }
        }
    }

    mutating func install(_ input: NetworkDefinition) {
        declarations[input.project] = input.declaration
        reservations[input.project] = input.reservations
        remember(Set(input.reservations.subnets.values), for: input.project)
    }

    mutating func commit(_ change: NetworkChange) {
        let project = change.project
        if change.retireProject {
            forget(project)
            return
        }
        if let desired = change.desired { declarations[project] = desired }
        if let fixed = change.reservations { reservations[project] = fixed }
        if let ranges = change.subnets { remember(ranges, for: project) }
    }

    mutating func release(_ project: String, retiring owner: ProjectID?) throws {
        if let current = declarations[project], current.id != owner {
            throw Problem("Cannot release a replacement network project: \(project)")
        }
        forget(project)
    }

    private mutating func forget(_ project: String) {
        subnets[project] = nil
        declarations[project] = nil
        reservations[project] = nil
    }

    func protectedAddresses(for request: NetworkAcquisition) -> [String: Set<String>] {
        let owner = request.registration.owner
        var reserved = request.excluding
        declarations[owner.project]?.protectAddresses(ofPeersOf: owner, in: &reserved)
        if let fixed = reservations[owner.project] {
            reserved.merge(fixed.reserved(excluding: [owner.service])) { $0.union($1) }
        }
        return reserved
    }
}
