import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI

package enum NetworkRetrySchedule {
    package static func delay(after attempts: Int) -> TimeInterval? {
        switch attempts {
        case 0: 1
        case 1: 3
        case 2: 10
        default: nil
        }
    }

    /// A past dispatch deadline permits an attempt. After a failed write it
    /// cannot also act as a zero-delay timer for the next observation.
    package static func afterFailure(remaining: Duration?) -> Duration? {
        remaining.map { max(.seconds(1), $0) }
    }

    /// A shifted wall clock may require a later observation, never an
    /// unbounded sleep. Dispatch checks the original date again.
    package static func remaining(until deadline: Date, at now: Date) -> Duration {
        .seconds(max(0, min(10, deadline.timeIntervalSince(now))))
    }
}

/// A durable reference to an unfinished release conveys no authority over a replacement.
package struct NetworkRelease: Codable, Equatable, Sendable {
    package let instance: InstanceID
    @CaseKind
    enum Operation: Equatable, Sendable {
        case cancel(Acquisition)
        case release(UUID, attachment: UUID?, generation: Generation?)
        case transfer(UUID, attachment: UUID?, LeaseTransfer)
    }

    let operation: Operation
    package private(set) var attempts = 0
    package private(set) var retryAt: Date?

    package var allocation: UUID? {
        switch operation {
        case .cancel: nil
        case .release(let id, _, _), .transfer(let id, _, _): id
        }
    }

    package var attachment: UUID? {
        switch operation {
        case .cancel: nil
        case .release(_, let id, _), .transfer(_, let id, _): id
        }
    }

    var acquisition: Acquisition? {
        if case .cancel(let pending) = operation { return pending }
        return nil
    }

    var transfer: LeaseTransfer? {
        if case .transfer(_, _, let change) = operation { return change }
        return nil
    }

    package func isAcquisition(for owner: Owner, target: ContainerID) -> Bool {
        guard case .cancel(let attempt) = operation, attempt.owner == owner,
            case .container(_, target) = attempt.identity
        else { return false }
        return true
    }

    package func accepts(_ lease: Lease) -> Bool {
        guard lease.instance == instance, lease.id == allocation else { return false }
        switch operation {
        case .cancel: return false
        case .release(_, _, let generation):
            return generation == nil || generation == lease.registration?.generation
        case .transfer(_, _, let change): return change.accepts(lease.registration)
        }
    }

    package func permitsRetirement(of lease: Lease, binding: NetworkBinding?) -> Bool {
        guard acquisition == nil, accepts(lease) else { return false }
        guard let binding else { return true }
        return binding.id == attachment
            && (binding.lease == lease || provesRetirement(of: binding, on: lease))
    }

    var awaitingFirstReturn: Bool {
        guard case .release = operation else { return false }
        return attempts == 0 && retryAt == nil
    }

    var retryDelay: Duration? {
        NetworkRetrySchedule.delay(after: attempts).map { .seconds($0) }
    }

    func remainingDelay(at now: Date) -> Duration? {
        guard let retryDelay else { return nil }
        guard let retryAt, retryAt > now else { return retryDelay }
        return NetworkRetrySchedule.remaining(until: retryAt, at: now)
    }

    mutating func markInitialAttempt(at now: Date) {
        guard attempts == 0, retryAt == nil else { return }
        retryAt = NetworkRetrySchedule.delay(after: attempts).map { now.addingTimeInterval($0) }
    }

    mutating func reserve(at now: Date = Date()) throws {
        guard retryDelay != nil else { throw Problem("Network cleanup attempts exhausted") }
        if let retryAt, retryAt > now { throw NetworkRetryDeferred(until: retryAt) }
        attempts += 1
        retryAt = NetworkRetrySchedule.delay(after: attempts).map { now.addingTimeInterval($0) }
    }

    init(acquiring registration: NetworkRegistration) {
        instance = registration.instance
        operation = .cancel(Acquisition(registration))
    }

    init(_ lease: Lease, binding: NetworkBinding?, transfer: LeaseTransfer? = nil) {
        instance = lease.instance
        if let transfer {
            operation = .transfer(lease.id, attachment: binding?.id, transfer)
        } else {
            operation = .release(
                lease.id,
                attachment: binding?.id,
                generation: lease.registration?.generation
            )
        }
    }
}


/// An owner can request one transition, never supply the updated counter.
/// Resolution and acquisition have separate evidence-bearing entry points.
package struct ReturnReservation: Sendable {
    private enum Action: Sendable {
        case retain(NetworkRelease)
        case dispatch
        case begin(NetworkRelease, AllocationTransfer?)
        case cancel
        case retry
    }

    package let target: ContainerID
    package let expected: NetworkRelease?
    private let action: Action
    private let clock: any LifecycleClock

    private init(_ action: Action, _ id: ContainerID, _ prior: NetworkRelease?, _ clock: any LifecycleClock) {
        self.action = action
        target = id
        expected = prior
        self.clock = clock
    }

    static func retain(
        _ lease: Lease,
        binding: NetworkBinding?,
        for id: ContainerID,
        clock: any LifecycleClock
    ) -> Self {
        Self(.retain(NetworkRelease(lease, binding: binding)), id, nil, clock)
    }

    static func dispatch(_ retained: NetworkRelease, for id: ContainerID, clock: any LifecycleClock) -> Self {
        Self(.dispatch, id, retained, clock)
    }

    static func begin(
        _ release: NetworkRelease,
        for id: ContainerID,
        replacing prior: NetworkRelease?,
        clock: any LifecycleClock
    ) -> Self {
        Self(.begin(release, nil), id, prior, clock)
    }

    static func transfer(_ request: AllocationTransfer, replacing prior: NetworkRelease?) -> Self {
        Self(.begin(request.release, request), request.target, prior, request.window.clock)
    }

    static func cancel(_ prior: NetworkRelease, for id: ContainerID, clock: any LifecycleClock) -> Self {
        Self(.cancel, id, prior, clock)
    }

    static func retry(_ prior: NetworkRelease, for id: ContainerID, clock: any LifecycleClock) -> Self {
        Self(.retry, id, prior, clock)
    }

    package var candidate: CandidateWriter? {
        guard case .begin(_, let transfer?) = action else { return nil }
        return transfer.window.writer
    }

    package var deliveryID: UUID? {
        guard case .begin(_, let transfer?) = action else { return nil }
        return transfer.release.transfer?.operation
    }

    package func validateOwner(
        revision: UInt64,
        stopped: Bool,
        history: RestartHistory?,
        demand: RestartIntent?
    ) throws {
        guard case .begin(_, let transfer?) = action else { return }
        guard transfer.revision == revision else { throw Problem("Allocation authority changed") }
        try transfer.window.validateOrigin(target: target, stopped: stopped, history: history, demand: demand)
    }

    package func reserving(from stored: NetworkRelease?) throws -> NetworkRelease {
        guard stored == expected else { throw Problem("Network cleanup owner changed") }
        let now = clock.wallNow
        switch action {
        case .retain(let next):
            guard stored == nil, next.awaitingFirstReturn else { throw Problem("Return already registered") }
            return next
        case .dispatch:
            guard var next = stored, next.awaitingFirstReturn else { throw Problem("Return already sent") }
            next.markInitialAttempt(at: now)
            return next
        case .begin(var next, let transfer):
            guard (next.transfer == nil) == (transfer == nil) else {
                throw Problem("Transfer requires allocation authority")
            }
            try transfer?.window.validateTime()
            guard next.attempts == 0, next.retryAt == nil, next.acquisition == nil else {
                throw Problem("Invalid initial return")
            }
            if let prior = stored {
                // The old attachment may already have been detached while
                // its lease is still held. Never substitute another binding.
                guard prior.instance == next.instance, prior.allocation == next.allocation,
                    next.attachment == nil || prior.attachment == next.attachment,
                    prior.transfer == nil, next.transfer != nil
                else { throw Problem("Invalid allocation transfer") }
            }
            next.markInitialAttempt(at: now)
            return next
        case .cancel:
            guard var next = stored, next.acquisition != nil, next.retryAt == nil, next.attempts == 0 else {
                throw Problem("Not an initial cancellation")
            }
            next.markInitialAttempt(at: now)
            return next
        case .retry:
            guard var next = stored else { throw Problem("Missing pending return") }
            try next.reserve(at: now)
            return next
        }
    }
}


/// Keep the on-disk keys stable. An ambiguous row must never select a cleanup path.
extension NetworkRelease {
    private struct Row: Codable {
        let instance: InstanceID
        let attempts: Int
        let retryAt: Date?
        let acquisition: Acquisition?
        let allocation: UUID?
        let attachment: UUID?
        let transfer: LeaseTransfer?
        let generation: Generation?
    }

    package init(from decoder: Decoder) throws {
        let row = try Row(from: decoder)
        guard (0...3).contains(row.attempts),
            row.attempts == 0 || (row.retryAt != nil) == (row.attempts < 3),
            row.retryAt?.timeIntervalSince1970.isFinite != false
        else { throw Problem("Invalid network retry count") }
        instance = row.instance
        attempts = row.attempts
        retryAt = row.retryAt
        switch (row.acquisition, row.allocation, row.transfer) {
        case (let pending?, nil, nil) where row.attachment == nil && row.generation == nil:
            operation = .cancel(pending)
        case (nil, let id?, nil):
            operation = .release(id, attachment: row.attachment, generation: row.generation)
        case (nil, let id?, let change?) where row.generation == nil:
            operation = .transfer(id, attachment: row.attachment, change)
        default:
            throw Problem("Invalid network cleanup operation")
        }
    }

    package func encode(to encoder: Encoder) throws {
        let generation: Generation?
        if case .release(_, _, let original) = operation { generation = original } else { generation = nil }
        try Row(
            instance: instance,
            attempts: attempts,
            retryAt: retryAt,
            acquisition: acquisition,
            allocation: allocation,
            attachment: attachment,
            transfer: transfer,
            generation: generation
        ).encode(to: encoder)
    }
}

/// A completion is scoped to one durable operation including its attempt count.
@Receipt
package struct NetworkResolution: Sendable {
    package let owner: Owner
    package let target: ContainerID
    package let pending: NetworkRelease
    package let restored: Bool
    package let accepted: Lease?
}


extension NetworkRelease {
    enum Evidence {
        case absent(NetworkSnapshot)
        case conflict(NetworkSnapshot)
        case accepted(Lease)
        case restored(Lease)
    }

    func resolve(_ evidence: Evidence, owner: Owner, target: ContainerID) throws -> NetworkResolution {
        let conflict = OwnershipConflict(owner: owner)
        var restored = false
        var accepted: Lease?
        switch evidence {
        case .absent(let state):
            guard state.leases[owner] == nil, state.bindings[owner] == nil else { throw conflict }
            if let acquisition {
                guard isAcquisition(for: owner, target: target),
                    try acquisition.next(in: state, instance: instance) == .complete
                else { throw conflict }
            }
        case .conflict(let state):
            guard isAcquisition(for: owner, target: target),
                state.instance == instance, state.conflicts[owner] != nil
            else { throw conflict }
        case .accepted(let lease), .restored(let lease):
            accepted = lease
            guard lease.owner == owner, lease.instance == instance, let registration = lease.registration,
                case .container(_, target) = registration.identity, registration.accepts(lease)
            else { throw conflict }
            switch operation {
            case .cancel(let acquisition):
                guard acquisition.owner == owner, acquisition.identity == registration.identity,
                    acquisition.original == registration.generation
                else { throw conflict }
                if case .restored = evidence { restored = true }
            case .transfer(_, _, let change):
                guard case .accepted = evidence, accepts(lease),
                    registration.transfer == change.operation
                else { throw conflict }
            case .release: throw conflict
            }
        }
        return NetworkResolution(
            owner: owner,
            target: target,
            pending: self,
            restored: restored,
            accepted: accepted
        )
    }
}


/// An advance changes the registered generation before the old NIC detaches.
/// Only this operation can bridge the two generations of the same allocation.
struct LeaseTransfer: Codable, Equatable, Sendable {
    let operation: UUID
    let initiator: UUID?
    let source: Generation
    let identity: NetworkOwner

    init(_ registration: NetworkRegistration, initiator: UUID? = nil) {
        operation = UUID()
        self.initiator = initiator
        source = registration.generation
        identity = registration.identity
    }

    func accepts(_ registration: NetworkRegistration?) -> Bool {
        guard let registration, registration.identity == identity else { return false }
        return registration.generation == source || registration.transfer == operation
    }
}


extension NetworkRelease {
    func provesRetirement(of prior: NetworkBinding, on current: Lease) -> Bool {
        attachment == prior.id && provesTransfer(from: prior.lease, to: current)
    }

    package func provesTransfer(from prior: Lease, to current: Lease) -> Bool {
        guard let transfer, allocation == current.id,
            current.instance == instance, prior.registration?.generation == transfer.source,
            prior.registration?.identity == transfer.identity,
            current.registration?.transfer == transfer.operation,
            current.registration?.identity == transfer.identity
        else { return false }
        var previous = current
        previous.registration = prior.registration
        return previous == prior
    }
}


package struct PendingNetworkRelease: Error, CustomStringConvertible {
    package let details: [String]
    package var description: String { "Stopped. Network cleanup pending: " + details.joined(separator: ", ") }
}


struct OwnershipConflict: Error, CustomStringConvertible {
    let owner: Owner
    var description: String { "Network ownership changed: \(owner.project)/\(owner.service)" }
}


/// The saved generation is only a comparison value. Authority comes from the
/// current registration returned by the network service.
struct Acquisition: Codable, Equatable, Sendable {
    let owner: Owner
    let identity: NetworkOwner
    let original: Generation
    let cancellation: UUID

    init(_ registration: NetworkRegistration) {
        owner = registration.owner
        identity = registration.identity
        original = registration.generation
        cancellation = UUID()
    }

    @CaseKind
    enum Step: Equatable {
        case invalidate(NetworkRegistration)
        case release(Lease)
        case complete
    }

    func next(in state: NetworkSnapshot, instance: InstanceID) throws -> Step {
        let lease = state.leases[owner]
        guard state.bindings[owner] == nil else { throw OwnershipConflict(owner: owner) }

        guard state.instance == instance, let current = state.registrations[owner] else {
            guard lease == nil else { throw OwnershipConflict(owner: owner) }
            return .complete
        }
        guard current.owner == owner, current.identity == identity, current.instance == instance,
            current.transaction == nil, lease.map(current.accepts) ?? true
        else { throw OwnershipConflict(owner: owner) }

        if current.generation == original { return .invalidate(current) }
        guard let lease else { return .complete }
        guard current.transfer == cancellation else { throw OwnershipConflict(owner: owner) }
        return .release(lease)
    }
}


extension NetworkCoordinator {
    /// Each successful step strictly reduces the remaining work. A lost reply
    /// permits observation, never an unbounded automatic resend.
    @discardableResult
    func cancel(
        _ pending: NetworkRelease,
        for owner: Owner,
        id: ContainerID,
        observed: NetworkSnapshot? = nil
    ) async throws -> NetworkSnapshot {
        guard let attempt = pending.acquisition, attempt.owner == owner,
            case .container(_, id) = attempt.identity
        else { throw OwnershipConflict(owner: owner) }

        let service = networks
        var state: NetworkSnapshot
        if let observed { state = observed } else { state = try await service.perform(.inspect) }
        if case .invalidate(let registration) = try attempt.next(in: state, instance: pending.instance) {
            do {
                try await service.perform(.advance(registration, attempt.cancellation))
            } catch {
                state = try await service.perform(.inspect)
                if case .invalidate = try attempt.next(in: state, instance: pending.instance) { throw error }
            }
            state = try await service.perform(.inspect)
        }

        if case .release(let lease) = try attempt.next(in: state, instance: pending.instance) {
            do {
                try await service.perform(.release(lease))
            } catch {
                state = try await service.perform(.inspect)
                guard try attempt.next(in: state, instance: pending.instance) == .complete else {
                    throw error
                }
                return state
            }
            state = try await service.perform(.inspect)
        }
        guard try attempt.next(in: state, instance: pending.instance) == .complete else {
            throw Problem("Unconfirmed acquisition cancellation")
        }
        return state
    }
}

/// A durable scan may outlive the occupant of a service name. Include
/// both the physical target and the lease generation in every wakeup.
package struct AllocationKey: Hashable, Sendable {
    package let owner: Owner
    package let target: ContainerID
    private let instance: InstanceID
    private let lease: UUID
    private let generation: Generation

    package init(_ allocation: Lease, for target: ContainerID) throws {
        guard let registration = allocation.registration,
            case .container(_, target) = registration.identity, registration.accepts(allocation)
        else { throw OwnershipConflict(owner: allocation.owner) }
        self.target = target
        owner = allocation.owner
        instance = allocation.instance
        lease = allocation.id
        generation = registration.generation
    }

    func matches(_ current: Lease) -> Bool {
        current.owner == owner && current.instance == instance && current.id == lease
            && current.registration?.generation == generation
    }
}

package struct NetworkCleanupInventory: Sendable {
    package enum Retry: Sendable {
        case waiting(ContainerID, AllocationWait)
        case exhausted(ContainerID, UUID)

        package var target: ContainerID {
            switch self {
            case .waiting(let id, _), .exhausted(let id, _): id
            }
        }
    }

    package var retries = [Owner: Retry]()
    package var allocations = Set<AllocationKey>()
    package var unverified = Set<AllocationKey>()
    package var returns = [ContainerID: Owner]()
    package var declarations = [String: SubnetRelease]()
    package var issues = [String: Problem]()

    package init() {}
}
