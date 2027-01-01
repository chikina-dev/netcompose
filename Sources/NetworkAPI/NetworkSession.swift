import Domain
import Foundation
import Synchronization

package struct NetworkEpoch: Equatable, Sendable {
    package let instance: InstanceID
    package let session: Generation

    package init(_ state: NetworkSnapshot) {
        instance = state.instance
        session = state.session
    }

    package func verify(_ state: NetworkSnapshot) throws {
        guard self == NetworkEpoch(state) else { throw Problem("Network session changed") }
    }
}


/// A successful handoff is only an intermediate result. The caller must
/// still recover the previous builder and protect all committed subnets.
public struct NetworkSession: Sendable {
    package let request: SessionHandoff
    package let subnets: [String: Set<String>]

    package init(_ request: SessionHandoff, subnets: [String: Set<String>]) {
        self.request = request
        self.subnets = subnets
    }

    public struct Ready: Sendable {
        package let snapshot: NetworkSnapshot
        private final class Absences: Sendable {
            let used = Mutex(Set<Owner>())
        }
        private let absences = Absences()
        private let peer: (any NetworkService)?

        fileprivate init(_ snapshot: NetworkSnapshot, peer: (any NetworkService)? = nil) {
            self.snapshot = snapshot
            self.peer = peer
        }

        /// A copy of the startup inventory cannot discharge a second return.
        /// The caller must still verify the local disk and return revision.
        package func takeAbsence(
            for owner: Owner,
            matching proposed: NetworkSnapshot,
            from service: any NetworkService
        ) -> Bool {
            guard let peer, (peer as AnyObject) === (service as AnyObject),
                NetworkEpoch(snapshot) == NetworkEpoch(proposed),
                snapshot.leases[owner] == nil, snapshot.bindings[owner] == nil,
                proposed.leases[owner] == nil, proposed.bindings[owner] == nil,
                snapshot.registrations[owner] == proposed.registrations[owner],
                !snapshot.transactions.values.contains(owner.project),
                !proposed.transactions.values.contains(owner.project)
            else { return false }
            return absences.used.withLock { $0.insert(owner).inserted }
        }
    }

    /// The transport holds only the acknowledged epoch, never a long-lived
    /// copy of the lease inventory. An observation cannot mint a Ready value.
    package struct Gate: Sendable {
        private enum Phase: Sendable {
            case closed, preparing
            case open(NetworkEpoch)
        }
        private var phase = Phase.closed

        package init() {}

        package mutating func begin() throws {
            try disconnect()
            phase = .preparing
        }

        package mutating func disconnect() throws {
            if case .preparing = phase { throw Problem("Network recovery in progress") }
            phase = .closed
        }

        package mutating func abandon() {
            if case .preparing = phase { phase = .closed }
        }

        package mutating func open(_ ready: Ready, authority: NetworkEpoch?) throws {
            guard case .preparing = phase, let authority, authority == NetworkEpoch(ready.snapshot)
            else { throw Problem("Stale network recovery") }
            phase = .open(authority)
        }

        package mutating func admit(_ command: NetworkCommand, authority: NetworkEpoch?) throws {
            switch command {
            case .inspect: return
            case .handoff: throw Problem("Use session recovery for network handoff")
            default:
                guard case .open(let epoch) = phase, epoch == authority else {
                    throw Problem("Network recovery pending")
                }
                if case .retireRequests = command { phase = .closed }
            }
        }
    }


    @_spi(NetworkDriver) public func establish(
        using peer: (any NetworkService)? = nil,
        sending send: @Sendable (NetworkCommand) async throws -> NetworkSnapshot
    ) async throws -> Ready {
        var progress = NetworkReadiness.unclaimed
        var state: NetworkSnapshot?
        while case .perform(let effect) = progress.decide(.recover) {
            try Task.checkCancellation()
            switch effect {
            case .handoff:
                let observed = try await send(.handoff(request))
                guard observed.instance == request.instance, observed.session != request.previous else {
                    throw Problem("Unable to confirm network session")
                }
                state = observed

            case .retireBuilder:
                guard let prior = state else { throw Problem("Missing network session") }
                let epoch = NetworkEpoch(prior)
                let commands = try prior.builderCleanup()
                for command in commands {
                    try epoch.verify(await send(command))
                }
                let current = commands.isEmpty ? prior : try await send(.inspect)
                try epoch.verify(current)
                try current.verifyBuilderRetired()
                state = current

            case .restoreReservations:
                guard let prior = state else { throw Problem("Missing network inventory") }
                state = try await protectReservations(in: prior, sending: send)
            }
            try progress.confirm(effect)
        }
        try Task.checkCancellation()
        guard progress.decide(.mutate) == .allow, let state else { throw Problem("Network recovery pending") }
        return Ready(state, peer: peer)
    }

    /// Handoff may add protection but cannot release a surviving declaration.
    /// Only a confirmed declaration change or retirement can narrow it.
    private func protectReservations(
        in inventory: NetworkSnapshot,
        sending send: @Sendable (NetworkCommand) async throws -> NetworkSnapshot
    ) async throws -> NetworkSnapshot {
        let epoch = NetworkEpoch(inventory)
        var verified = inventory
        for project in subnets.keys.sorted() {
            let current = verified.protectedSubnets[project, default: []]
            let required = current.union(subnets[project, default: []])
            guard required != current else { continue }
            let receipt = try await send(.declare(project, required))
            try epoch.verify(receipt)
            guard let applied = receipt.protectedSubnets[project], required.isSubset(of: applied)
            else { throw Problem("Subnet protection unconfirmed for \(project)") }
            verified.protectedSubnets[project] = applied
        }
        return verified
    }
}


extension NetworkSnapshot {
    package func builderCleanup() throws -> [NetworkCommand] {
        var commands = [NetworkCommand]()
        if let binding = bindings[.builder] { commands.append(.detach(binding)) }
        if let lease = leases[.builder] { commands.append(.release(lease)) }
        if let registration = registrations[.builder] {
            guard case .builder(let id) = registration.identity, let link = registration.requests.first
            else { throw Problem("Unrecognized builder registration") }
            commands.append(.builder(try BuilderRegistration(.unregister, id: id, link: link, after: self)))
        }
        return commands
    }

    fileprivate func verifyBuilderRetired() throws {
        guard registrations[.builder] == nil, bindings[.builder] == nil, leases[.builder] == nil,
            names[.builder] == nil
        else { throw Problem("Builder network retirement unconfirmed") }
    }
}
