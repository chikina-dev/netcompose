import Domain
import Foundation

/// Registration order belongs to the shared builder slot; the VM identity changes on replacement.
public struct BuilderRegistration: Codable, Equatable, Sendable {
    package enum Action: Codable, Sendable { case register, unregister }

    package let id: BuilderID
    package let operation: UUID
    package let order: RegistrationOrder
    package let action: Action
    package let link: Attachment

    package init(
        _ action: Action,
        id: BuilderID,
        link: Attachment,
        after state: NetworkSnapshot
    ) throws {
        try self.init(
            action,
            id: id,
            link: link,
            session: state.session,
            previous: state.registrationNumbers[.builder, default: 0]
        )
    }

    private init(
        _ action: Action,
        id: BuilderID,
        link: Attachment,
        session: Generation,
        previous: UInt64
    ) throws {
        guard previous < UInt64.max else { throw Problem("Builder registration order exhausted") }
        self.action = action
        self.id = id
        self.link = link
        operation = UUID()
        order = RegistrationOrder(session: session, number: previous + 1)
    }

    package func cancellation() throws -> Self {
        try Self(.unregister, id: id, link: link, session: order.session, previous: order.number)
    }
}


extension NetworkService {
    package func registerBuilder(_ id: BuilderID, link: Attachment) async throws -> Lease {
        let state = try await perform(.inspect)
        let change = try BuilderRegistration(.register, id: id, link: link, after: state)
        do {
            let registered = try await perform(.builder(change))
            guard let entry = registered.registrations[.builder], entry.identity == .builder(id) else {
                throw Problem("Builder registration was superseded")
            }
            let result = try await perform(.acquire(NetworkAcquisition(registration: entry)))
            guard let lease = result.leases[.builder], lease.registration?.identity == .builder(id) else {
                throw Problem("Missing builder allocation")
            }
            return lease
        } catch {
            _ = try? await perform(.builder(change.cancellation()))
            throw error
        }
    }

    package func unregisterBuilder(_ id: BuilderID) async throws {
        let state = try await perform(.inspect)
        guard let registered = state.registrations[.builder],
            registered.identity == .builder(id), let link = registered.requests.first
        else { return }
        try await perform(.builder(BuilderRegistration(.unregister, id: id, link: link, after: state)))
    }
}

/// The worker may be gone while the peer still holds one or more of
/// its resources. A later registration is never part of this observation.
package struct BuilderNetwork: Equatable, Sendable {
    fileprivate let epoch: NetworkEpoch
    private let registration: NetworkRegistration?
    private let lease: Lease?
    private let binding: NetworkBinding?

    package init?(_ state: NetworkSnapshot) {
        epoch = NetworkEpoch(state)
        registration = state.registrations[.builder]
        lease = state.leases[.builder]
        binding = state.bindings[.builder]
        if registration == nil && lease == nil && binding == nil { return nil }
    }

    package var description: String {
        var parts = [String]()
        if let binding { parts.append("detach \(binding.id)") }
        if let lease { parts.append("release \(lease.id)") }
        if let registration, case .builder(let id) = registration.identity {
            parts.append("unregister \(id)")
        }
        return "Builder network cleanup pending (\(epoch.instance)): " + parts.joined(separator: ", ")
    }

    fileprivate func cleanup(in current: NetworkSnapshot) throws -> [NetworkCommand] {
        try epoch.verify(current)
        guard BuilderNetwork(current) == self else { return [] }
        if let binding, binding.lease != lease { throw Problem("Inconsistent builder binding") }
        if let lease, registration?.accepts(lease) != true {
            throw Problem("Unverified builder allocation")
        }
        return try current.builderCleanup()
    }
}

extension NetworkService {
    package func retireBuilder(_ observed: BuilderNetwork) async throws {
        let commands = try await observed.cleanup(in: readOnlySnapshot())
        guard !commands.isEmpty else { return }
        for command in commands {
            try Task.checkCancellation()
            try await perform(command)
        }
        let verified = try await readOnlySnapshot()
        try observed.epoch.verify(verified)
        guard BuilderNetwork(verified) == nil else { throw Problem(observed.description) }
    }
}
