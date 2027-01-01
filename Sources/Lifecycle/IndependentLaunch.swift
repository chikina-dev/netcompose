import Domain
import Foundation
import NetworkAPI

/// A choice describes exactly one resource. A held lease does not
/// prove that the disk is still available at VM dispatch.
enum IndependentStep: Equatable, Sendable {
    case acquire
    case verify(UUID)
    case launch(UUID)
    case release(UUID)

    static func required(held: UUID?, checked: UUID?) -> Self {
        guard let held else { return .acquire }
        return checked == held ? .launch(held) : .verify(held)
    }

    var resource: LaunchResource {
        switch self {
        case .acquire, .release: .allocation
        case .verify: .disk
        case .launch: .container
        }
    }
}


struct IndependentLaunch: ResourceReconciliation {
    typealias Demand = Controller.IndependentDemand

    struct Key: Equatable, Sendable {
        let target: ContainerID
        let source: Demand.Source
        let step: IndependentStep
        var kind: LaunchResource { step.resource }
    }

    private enum Progress {
        case observing(checked: UUID?)
        case returning(Lease, Error)
        case finished(Swift.Result<Void, Error>)
    }

    private let owner: IndependentOwner
    private var progress = Progress.observing(checked: nil)

    init(_ member: Controller, _ demand: Demand) {
        owner = IndependentOwner(member: member, demand: demand)
    }

    func restoreReplacement(on queue: ResourceQueue) async throws {
        guard case .replacement(let transaction, let prior) = owner.demand.source else {
            throw Problem("Expected a replacement")
        }
        try await converge(on: queue, as: .replacement(transaction, owner.demand.target, prior))
    }

    func nextProposal() async throws -> Key? {
        switch progress {
        case .observing(let checked):
            let held = try await owner.attachment()
            return owner.key(.required(held: held, checked: checked))
        case .returning(let unused, _): return owner.key(.release(unused.id))
        case .finished: return nil
        }
    }

    mutating func apply(_ proposal: Key) async throws {
        guard owner.key(proposal.step) == proposal else { throw Problem("Foreign independent launch") }
        guard try await nextProposal() == proposal else { return }

        switch (proposal.step, progress) {
        case (.acquire, .observing):
            do { try await owner.acquire() } catch { progress = .finished(.failure(error)) }
        case (.verify(let lease), .observing):
            do {
                try await owner.verify(lease)
                progress = .observing(checked: lease)
            } catch { try await reject(error, lease: lease) }
        case (.launch(let lease), .observing):
            do {
                try await owner.dispatch(lease)
                progress = .finished(.success(()))
            } catch { try await reject(error, lease: lease) }
        case (.release, .returning(let unused, let failure)):
            // A failed return remains discoverable in the allocation journal.
            try? await owner.release(unused)
            progress = .finished(.failure(failure))
        default: throw Problem("Stale independent delivery")
        }
    }

    private mutating func reject(_ error: Error, lease: UUID) async throws {
        if let unused = try await owner.retainUnused(lease) {
            progress = .returning(unused, error)
        } else {
            progress = .finished(.failure(error))
        }
    }

    func resolve() throws {
        guard case .finished(let result) = progress else { throw Problem("Incomplete independent launch") }
        try result.get()
    }
}


/// The queue binds one owner to a fixed demand. Every resource takes
/// its own slot and rebuilds the declaration before it changes anything.
private struct IndependentOwner: Sendable {
    let member: Controller
    let demand: Controller.IndependentDemand

    func key(_ step: IndependentStep) -> IndependentLaunch.Key {
        .init(target: demand.target, source: demand.source, step: step)
    }

    private func address(_ kind: LaunchResource) -> ResourceQueue.Key {
        .launchInput(demand.target, member.identity, kind)
    }

    func attachment() async throws -> UUID? {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            _ = try await member.independentDeclaration(demand, using: permit)
            let current = try await member.allocationObservation(permit)
            guard !current.unresolved else { throw OwnershipConflict(owner: member.owner) }
            guard current.binding == nil, let lease = current.allocation else { return nil }
            if !lease.links.isEmpty {
                guard try member.networkStore.heldAllocation(demand.target) == lease else {
                    throw OwnershipConflict(owner: member.owner)
                }
            }
            return lease.id
        }
    }

    func acquire() async throws {
        try await ResourceAction(address(.allocation)) {
            try await AllocationResource.attach(demand, to: member)
        }.run(on: member.launches.resources)
    }

    func verify(_ lease: UUID) async throws {
        try await ResourceAction(address(.disk)) {
            try await DiskResource.verify(demand, lease: lease, on: member)
        }.run(on: member.launches.resources)
    }

    func dispatch(_ lease: UUID) async throws {
        try await ResourceAction(address(.container)) {
            try await VMReconciliation.dispatch(demand, lease: lease, on: member)
        }.run(on: member.launches.resources)
    }

    func retainUnused(_ lease: UUID) async throws -> Lease? {
        try await ResourceAction(address(.allocation)) {
            try await AllocationResource.retainUnused(lease, target: demand.target, on: member)
        }.run(on: member.launches.resources)
    }

    func release(_ unused: Lease) async throws {
        try await ResourceAction(address(.allocation)) {
            let claim = try await AllocationRelease.unused(unused, target: demand.target, on: member)
            try await claim?.deliver(to: member)
        }.run(on: member.launches.resources)
    }
}


extension AllocationResource {
    static func attach(_ demand: Controller.IndependentDemand, to member: Controller) async throws {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            let request = try await member.independentDeclaration(demand, using: permit)
            let lease = try await attachment(for: request, on: member, using: permit)
            let observed = try await member.allocationObservation(permit)
            guard observed.allocation == lease, observed.binding == nil, !observed.unresolved else {
                throw OwnershipConflict(owner: member.owner)
            }
        }
    }

    static func retainUnused(_ id: UUID, target: ContainerID, on member: Controller) async throws -> Lease? {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            guard await !member.hasGuest else { return nil }
            let current = try await member.allocationObservation(permit)
            guard current.target == target, let lease = current.allocation, lease.id == id else { return nil }
            if !lease.links.isEmpty, !current.unresolved {
                try await member.retainDiscoveredLease(lease, using: permit)
            }
            return lease
        }
    }
}

extension DiskResource {
    static func verify(
        _ demand: Controller.IndependentDemand,
        lease: UUID,
        on member: Controller
    ) async throws {
        let request = try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            let request = try await member.independentDeclaration(demand, using: permit)
            guard await member.lease?.id == lease else { throw OwnershipConflict(owner: member.owner) }
            return request
        }
        guard try await observeWriter(for: request, on: member) == demand.target else {
            throw Problem("Foreign disk observation")
        }
    }
}

extension VMReconciliation {
    static func dispatch(
        _ demand: Controller.IndependentDemand,
        lease id: UUID,
        on member: Controller
    ) async throws {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            let request = try await member.independentDeclaration(demand, using: permit)
            guard let lease = await member.lease, lease.id == id else {
                throw OwnershipConflict(owner: member.owner)
            }
            try await dispatch(request, attachment: lease, on: member, using: permit)
        }
    }
}


/// The registration covers admission and result delivery as well as the
/// queued work. Losing the task drops the registration, never the exit.
package enum PolicyLaunch {
    package static func retry(
        _ member: Controller,
        ticket: RestartTicket,
        command: any CommandAuthority
    ) async {
        guard member.launches.registerPolicy(ticket.exit) else { return }
        defer { member.launches.finishPolicy(ticket.exit) }
        do {
            try await deliver(member, ticket: ticket, command: command)
        } catch { return }
    }

    private static func deliver(
        _ member: Controller,
        ticket: RestartTicket,
        command: any CommandAuthority
    ) async throws {
        let demand = try await Controller.withMutations([member]) { slots in
            try await member.policyDemand(ticket, command: command, using: slots.permit(for: member))
        }
        guard let demand else { return }
        let result: Swift.Result<Void, Error>
        do {
            try await IndependentLaunch(member, demand).converge(
                on: member.launches.resources,
                as: .policy(ticket.container, ticket.exit)
            )
            result = .success(())
        } catch is ExpiredLaunchWindow {
            result = .failure(ExpiredRetryAdmission(ticket: ticket))
        } catch { result = .failure(error) }
        try await Controller.withMutations([member]) { slots in
            try await member.retryObserved(ticket, result: result, using: slots.permit(for: member))
        }
    }
}
