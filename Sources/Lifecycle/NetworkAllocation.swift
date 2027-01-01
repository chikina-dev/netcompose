import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Synchronization

/// A declaration supplies registrations. It never grants a VM launch or
/// fabricates a lease for a missing participant.
package struct NetworkResource: Sendable {
    private let networks: any NetworkService

    package init(_ networks: any NetworkService) { self.networks = networks }

    package struct Preparation: Sendable {
        package let snapshot: CandidateSnapshot
        package let order: RegistrationOrder?
        package let leases: [Owner: Lease]

        fileprivate init(_ snapshot: CandidateSnapshot, change: NetworkChange, leases: [Owner: Lease]) {
            self.snapshot = snapshot
            order = change.order
            self.leases = leases
        }
    }

    package func prepare(
        _ snapshot: CandidateSnapshot,
        using writer: CandidateWriter,
        storage: any NetworkPreparationStore
    ) async throws -> Preparation {
        var change = snapshot.request
        let leases = try await prepare(&change, using: writer, storage: storage)
        return Preparation(snapshot, change: change, leases: leases)
    }

    private func prepare(
        _ request: inout NetworkChange,
        using writer: CandidateWriter,
        storage: any NetworkPreparationStore
    ) async throws -> [Owner: Lease] {
        let candidate = try storage.candidate(request.id)
        guard candidate.request == request, candidate.enables(.network(request.id)),
            try candidate.intent.networkRequirements(in: request.project) == request.requests
        else { throw Problem("Unverified network declarations") }
        if request.needsNetwork {
            let snapshot = try await NetworkCoordinator.prepare(
                &request,
                networks: networks,
                storage: storage,
                writer: writer
            )
            guard let declaration = request.desired, Set(snapshot.leases.keys) == Set(request.requests.keys)
            else {
                throw Problem("Incomplete network preparation")
            }
            for (owner, lease) in snapshot.leases {
                guard lease.owner == owner, lease.instance == snapshot.instance,
                    lease.requests == request.requests[owner]
                else { throw OwnershipConflict(owner: owner) }
                if lease.requests.isEmpty, lease.links.isEmpty { continue }
                guard let id = declaration.containers?[owner.service],
                    let registration = lease.registration,
                    registration.identity == .container(declaration.id, id),
                    registration.accepts(lease)
                else { throw OwnershipConflict(owner: owner) }
            }
            return snapshot.leases
        }
        let instance = InstanceID()
        return Dictionary(
            uniqueKeysWithValues: request.requests.keys.map { owner in
                (owner, Lease(instance: instance, owner: owner, links: [], requests: []))
            }
        )
    }

    package func allocate(
        _ batch: AllocationBatch,
        reservations: [Owner: AllocationReservation],
        networkReady: Bool
    ) async -> [Owner: Result<Lease, Error>] {
        await batch.reconcile(reservations, using: networks, networkReady: networkReady)
    }

    func commit(_ permit: consuming NetworkCommit, observed: InstanceID? = nil) async throws {
        let change = permit.change
        let id = change.id
        let expected = NetworkReceipt(
            project: change.project,
            projectID: change.desired?.id,
            decision: .commit
        )
        if let observed, let original = change.instance, original != observed {
            throw Problem("Network decision belongs to a different instance")
        }
        let instance = observed ?? change.instance
        let state: NetworkSnapshot
        do {
            state = try await networks.perform(.commit(id))
        } catch {
            // A lost reply authorizes one observation, never a second send.
            state = try await networks.readOnlySnapshot()
        }
        guard instance == nil || instance == state.instance, state.receipts[id] == expected else {
            throw Problem("Missing or stale network receipt for \(id)")
        }
    }

    package func reconcile(_ definition: NetworkDefinition) async throws -> NetworkSnapshot {
        try Task.checkCancellation()
        let state = try await networks.perform(.define(definition))
        for (owner, entry) in state.registrations where owner.project == definition.project {
            guard entry.owner == owner, entry.instance == state.instance,
                case .container(definition.declaration.id, _) = entry.identity
            else { throw OwnershipConflict(owner: owner) }
        }
        return state
    }
}


/// All owners that discover the same missing registration after a session
/// change share the declaration. Their allocation reservations stay separate.
struct DefinitionReview: SharedReconciliation {
    struct Input: Equatable, Sendable {
        let project: String
        let declaration: Declaration
        let reservations: NetworkReservations
        let epoch: NetworkEpoch
    }

    let input: Input
    private let networks: any NetworkService
    private var observed: NetworkSnapshot?

    init(_ definition: NetworkDefinition, epoch: NetworkEpoch, networks: any NetworkService) {
        input = Input(
            project: definition.project,
            declaration: definition.declaration,
            reservations: definition.reservations,
            epoch: epoch
        )
        self.networks = networks
    }

    func submit(on queue: ResourceQueue) async throws -> ResourceResult<NetworkSnapshot> {
        try Task.checkCancellation()
        return try await queue.share(self, as: .definition(input.project))
    }

    func nextProposal() -> ProjectID? { observed == nil ? input.declaration.id : nil }

    mutating func apply(_ id: ProjectID) async throws {
        guard id == nextProposal() else { throw Problem("Network definition superseded") }
        let definition = NetworkDefinition(
            project: input.project,
            declaration: input.declaration,
            reservations: input.reservations
        )
        let result = try await NetworkResource(networks).reconcile(definition)
        try input.epoch.verify(result)
        observed = result
    }

    func resolve() throws -> NetworkSnapshot {
        guard let observed else { throw Problem("Network declaration not observed") }
        return observed
    }
}


/// An allocation can be part of a host-wide address plan or sent individually.
/// Both paths consume the same durable cancellation record exactly once.
package final class AllocationReservation: Sendable {
    private let storage: any NetworkStore
    private let registration: NetworkRegistration
    private let admission: Mutex<AllocationAdmission?>
    let pending: NetworkRelease

    fileprivate init(
        storage: any NetworkStore,
        registration: NetworkRegistration,
        admission: AllocationAdmission
    ) {
        self.storage = storage
        self.registration = registration
        pending = admission.pending
        self.admission = Mutex(admission)
    }

    private func claim(for owner: Owner, links: [Attachment]) throws -> NetworkRegistration {
        guard registration.owner == owner, registration.requests == links
        else { throw OwnershipConflict(owner: owner) }
        // Individual and batch drivers share a single handoff. A lost
        // COMMIT reply can only be resolved by the original claimant.
        let grant = try admission.withLock { current in
            guard let grant = current else { throw Problem("Allocation already claimed") }
            current = nil
            return grant
        }
        try grant.timing.authorized(for: owner) {
            try storage.beginAllocationDelivery(AllocationDelivery(grant, owner: owner))
        }
        return registration
    }

    func acquire(
        previous: [Link],
        excluding: [String: Set<String>],
        using networks: any NetworkService
    ) async throws -> NetworkSnapshot {
        let entry = try claim(for: registration.owner, links: registration.requests)
        return try await networks.perform(
            .acquire(NetworkAcquisition(registration: entry, previous: previous, excluding: excluding))
        )
    }

    fileprivate func bind(_ request: RestorationRequest) throws -> RestorationRequest {
        var request = request
        request.registration = try claim(for: request.owner, links: request.links)
        return request
    }
}


package struct DecisionSelection: Equatable {
    private let action: Action
    private let project: String
    private let services: Set<String>
    private let images: RemoveImages?

    package init?(_ input: any CommandInput) {
        project = input.project
        switch input.command {
        case .project(let kind, let specs, let selected) where kind != .stop:
            action = kind
            services = kind == .up && selected.isEmpty ? Set((specs ?? [:]).keys) : Set(selected)
            images = nil
        case .lifecycle(let kind, _) where kind != .stop:
            action = kind
            services = [input.service]
            images = nil
        case .up(let spec, let selected, _), .foregroundUp(let spec, let selected, _):
            action = .up
            guard let targets = try? spec.order(roots: selected) else { return nil }
            services = Set(targets)
            images = nil
        case .down(let selected, let mode):
            action = .down
            services = Set(selected)
            images = mode
        default: return nil
        }
    }
}

/// No original CLI selection survived with a peer-only prepare. Only a
/// live full-project down can accept its outstanding withdrawal.
package struct WithdrawalAdmission: Sendable {
    package let request: OperationRequest
    package let owner: RemoteAbort

    package static func coversProject(_ command: ServiceCommand) -> Bool {
        switch command {
        case .project(.down, nil, let names), .down(let names, _): names.isEmpty
        default: false
        }
    }
}

package struct DecisionRetry: Sendable, Equatable {
    package let operation: UUID
    package let transaction: TransactionID
    package let project: String
    private let incarnation: ProjectID?

    package init(request: OperationRequest, transaction: TransactionID) {
        operation = request.id
        project = request.project
        incarnation = request.incarnation
        self.transaction = transaction
    }

}

/// A queue may duplicate a notice. Only this session's execution side
/// can exchange the registration for one attempt at the original decision.
package final class DecisionRegistration: Sendable {
    fileprivate enum Purpose: Sendable {
        case retry(any ClientCommand)
        case withdrawal(RemoteAbort)
    }

    package let key: DecisionRetry
    fileprivate let purpose: Purpose
    private let issuer: Mutex<UUID?>

    fileprivate init(_ key: DecisionRetry, _ purpose: Purpose, session: UUID) {
        self.key = key
        self.purpose = purpose
        self.issuer = Mutex(session)
    }

    fileprivate func requireLive(in session: UUID) throws {
        guard issuer.withLock({ $0 == session }) else {
            throw Problem("Foreign or spent decision registration")
        }
    }

    fileprivate func take(in session: UUID) throws {
        try issuer.withLock { current in
            guard current == session else { throw Problem("Foreign or spent decision registration") }
            current = nil
        }
    }
}


/// The intake can select and register. Neither the underlying store nor
/// the retry window crosses this boundary.
package struct DecisionIntake: Sendable {
    private let session: UUID
    private let selectRetry: @Sendable (any CommandInput) throws -> DecisionRetry?
    private let selectWithdrawal: @Sendable (String) throws -> RemoteAbort?
    private let record: @Sendable (WithdrawalAdmission) throws -> Void

    init(store: any LifecycleStorage, session: UUID) {
        self.session = session
        selectRetry = { try store.pendingDecisionRetry($0) }
        selectWithdrawal = { project in
            let file = try store.files(project: project, service: "recovery")
            guard let id = try file.pendingAbort(), try file.ownsRemoteAbort(id),
                try file.cleanupExhausted(id)
            else { return nil }
            return try file.remoteAbort(id)
        }
        record = { try store.admitWithdrawal($0) }
    }

    package func retry(for input: any ClientCommand) throws -> DecisionRetry? {
        try selectRetry(input)
    }

    package func withdrawal(for input: any CommandInput) throws -> RemoteAbort? {
        guard input is any ClientCommand, WithdrawalAdmission.coversProject(input.command) else { return nil }
        return try selectWithdrawal(input.project)
    }

    package func accept(_ owner: RemoteAbort, for request: OperationRequest) throws -> DecisionRegistration {
        guard request.action == .down, request.project == owner.project,
            WithdrawalAdmission.coversProject(request.command)
        else { throw Problem("Not a project retirement") }
        try record(WithdrawalAdmission(request: request, owner: owner))
        let key = DecisionRetry(request: request, transaction: owner.id)
        return DecisionRegistration(key, .withdrawal(owner), session: session)
    }

    package func accept(
        _ decision: DecisionRetry,
        from input: any ClientCommand,
        notifying observer: AsyncStream<UUID>.Continuation?
    ) throws -> DecisionRegistration {
        try Task.checkCancellation()
        guard try retry(for: input) == decision else { throw Problem("Decision owner changed") }
        let receipt = DecisionRegistration(decision, .retry(input), session: session)
        observer?.yield(decision.operation)
        return receipt
    }
}


package struct DecisionDelivery: Sendable {
    private let store: any LifecycleStorage
    private let session: UUID

    init(store: any LifecycleStorage, session: UUID) {
        self.store = store
        self.session = session
    }

    /// A pending registration can establish the session needed to observe
    /// its owner. Delivery still consumes it and rechecks the owner's row.
    package func requirePending(_ registration: DecisionRegistration) throws {
        try registration.requireLive(in: session)
        let key = registration.key
        let pending: Bool
        switch registration.purpose {
        case .retry(let command): pending = try store.pendingDecisionRetry(command) == key
        case .withdrawal(let owner): pending = try store.pendingWithdrawal(key) == owner
        }
        guard pending else { throw UnknownDecision(transaction: key.transaction) }
    }

    package func withdrawal(_ registration: DecisionRegistration) throws -> (RemoteAbort, RestorationBudget) {
        guard case .withdrawal(let expected) = registration.purpose else {
            throw Problem("Expected withdrawal")
        }
        try registration.take(in: session)
        let owner = try store.pendingWithdrawal(registration.key)
        guard owner == expected else { throw UnknownDecision(transaction: expected.id) }
        return (owner, RestorationBudget(decisionRetry: registration.key, withdrawal: owner))
    }

    package func retry(
        _ registration: DecisionRegistration,
        for command: any ClientCommand
    ) throws -> RestorationBudget? {
        guard case .retry = registration.purpose else { throw Problem("Expected decision retry") }
        try registration.take(in: session)
        guard try store.pendingDecisionRetry(command) == registration.key else { return nil }
        return RestorationBudget(decisionRetry: registration.key)
    }
}

package struct WithdrawalRetry: Sendable {
    package let key: DecisionRetry
    package let owner: RemoteAbort
}

/// Manual reconciliation is scoped at admission. Inventory workers cannot
/// turn an automatic retry into a fresh command by choosing a flag or clock.
public struct RestorationBudget: Sendable {
    private let override: RetryOverride?
    private var selected: String? { override?.project }

    // A decision and its final declaration may share a transaction ID.
    // Copies of a budget share both the delivery rights and their expiry.
    enum Leg: Hashable, Sendable { case decision, declaration }

    private final class RetryWindow: Sendable {
        let request: DecisionRetry
        let remaining: Mutex<Set<Leg>>
        let withdrawal: RemoteAbort?
        init(_ request: DecisionRetry, withdrawal: RemoteAbort?) {
            self.request = request
            self.withdrawal = withdrawal
            remaining = Mutex(withdrawal == nil ? [.decision, .declaration] : [.decision])
        }
    }
    private let decisionRetry: RetryWindow?

    private init() {
        override = nil
        decisionRetry = nil
    }

    fileprivate init(decisionRetry: DecisionRetry, withdrawal: RemoteAbort? = nil) {
        override = nil
        self.decisionRetry = RetryWindow(decisionRetry, withdrawal: withdrawal)
    }

    enum Delivery: Sendable {
        case initial
        case automatic
        case retry(DecisionRetry)
        case withdrawal(WithdrawalRetry)
        case simulated(RetryOverride)
    }

    func take(_ leg: Leg, for id: TransactionID?) throws -> Delivery {
        if let override { return .simulated(override) }
        guard let window = decisionRetry, window.request.transaction == id else { return .automatic }
        guard window.remaining.withLock({ $0.remove(leg) != nil }) else {
            throw Problem("Expired network decision delivery")
        }
        if let owner = window.withdrawal {
            return .withdrawal(WithdrawalRetry(key: window.request, owner: owner))
        }
        return .retry(window.request)
    }

    package func closeDecision() {
        decisionRetry?.remaining.withLock { $0.removeAll() }
    }

    package static let automatic = Self()
    package var isAutomatic: Bool { selected == nil }

    init(_ override: RetryOverride) {
        self.override = override
        decisionRetry = nil
    }

    package func requireScope(_ project: String) throws {
        if let decisionRetry, decisionRetry.request.project != project {
            throw Problem("Foreign decision retry")
        }
        guard selected == nil || selected == "" || selected == project else {
            throw Problem("Restoration authority belongs to another project")
        }
    }

    func charge(for owner: Owner, clock: any LifecycleClock) throws -> (any LifecycleClock)? {
        guard let selected else { return clock }
        guard selected.isEmpty || selected == owner.project else { throw OwnershipConflict(owner: owner) }
        return nil
    }
}

/// The driver consumes the reservation at the store's serialization
/// point. Neither an observed lease nor a persisted ID can start it again.
package struct AllocationDelivery: Sendable {
    package let admission: AllocationAdmission
    package let owner: Owner

    fileprivate init(_ admission: AllocationAdmission, owner: Owner) {
        self.admission = admission
        self.owner = owner
    }

    init(_ transfer: AllocationTransfer, owner: Owner) {
        self.init(
            AllocationAdmission(
                pending: transfer.release,
                target: transfer.target,
                revision: transfer.revision,
                timing: .launch(transfer.window)
            ),
            owner: owner
        )
    }

    package func check(
        revision: UInt64,
        stopped: Bool,
        history: RestartHistory?,
        demand: RestartIntent?
    ) throws {
        try Task.checkCancellation()
        guard revision == admission.revision else { throw OwnershipConflict(owner: owner) }
        try admission.validateWindow(stopped: stopped, history: history, demand: demand)
    }
}

package struct AllocationAdmission: Sendable {
    private let acquisitionID = UUID()
    package var deliveryID: UUID { pending.transfer?.operation ?? acquisitionID }
    package let pending: NetworkRelease
    package let target: ContainerID
    package let revision: UInt64
    enum Timing: Sendable {
        case launch(AllocationWindow)
        case recovery((any LifecycleClock)?)

        func authorized<Value>(for owner: Owner, _ body: () throws -> Value) throws -> Value {
            switch self {
            case .launch(let window): return try window.authorized(for: owner, body)
            case .recovery: return try body()
            }
        }
    }

    let timing: Timing

    package func validateWindow(stopped: Bool, history: RestartHistory?, demand: RestartIntent?) throws {
        if case .launch(let window) = timing {
            try window.validateOrigin(target: target, stopped: stopped, history: history, demand: demand)
            try window.validateTime()
        }
    }

    package var candidate: CandidateWriter? {
        if case .launch(let window) = timing { return window.writer }
        return nil
    }

    package var recoveryClock: (any LifecycleClock)? {
        if case .recovery(let clock) = timing { return clock }
        return nil
    }
}


extension NetworkCoordinator {
    func reserveAllocation(
        _ registration: NetworkRegistration,
        for record: Record,
        in storage: any NetworkStore,
        revision: UInt64,
        timing: AllocationAdmission.Timing
    ) throws -> AllocationReservation {
        let owner = Owner(project: storage.project, service: record.service)
        guard cleanup == .clear, registration.owner == owner, registration.transaction == nil,
            !registration.requests.isEmpty, registration.requests == record.boot.spec.networks,
            case .container(let project, record.id) = registration.identity,
            try storage.owns(record, projectID: project)
        else { throw OwnershipConflict(owner: owner) }

        let admission = AllocationAdmission(
            pending: NetworkRelease(acquiring: registration),
            target: record.id,
            revision: revision,
            timing: timing
        )
        try timing.authorized(for: owner) { try storage.reserveAcquisition(admission) }
        return AllocationReservation(storage: storage, registration: registration, admission: admission)
    }
}


/// The session protects fixed ranges before any allocation. A delayed batch
/// may request leases but can never recreate a retired declaration.
package struct AllocationBatch: Sendable {
    private let requests: [RestorationRequest]
    private let fixed: [String: Set<String>]
    private let epoch: NetworkEpoch?

    package init(
        projects: [ProjectSpec],
        reservations: [String: NetworkReservations],
        previous: [Owner: [Link]],
        epoch: NetworkEpoch? = nil
    ) {
        self.epoch = epoch
        requests = RestorationRequest.requests(projects, reservations: reservations, previous: previous)
        fixed = reservations.mapValues { Set($0.subnets.values) }.filter { !$0.value.isEmpty }
    }

    fileprivate func reconcile(
        _ reservations: [Owner: AllocationReservation],
        using networks: any NetworkService,
        networkReady: Bool
    ) async -> [Owner: Result<Lease, Error>] {
        var result = [Owner: Result<Lease, Error>]()
        var authorized = [RestorationRequest]()
        for request in requests {
            let owner = request.owner
            if request.links.isEmpty {
                result[owner] = .success(Lease(instance: InstanceID(), owner: owner, links: [], requests: []))
                continue
            }
            guard networkReady else {
                result[owner] = .failure(Problem("Network reset pending"))
                continue
            }
            guard let reservation = reservations[owner] else { continue }
            do { authorized.append(try reservation.bind(request)) } catch { result[owner] = .failure(error) }
        }

        // Even with no new leases, check the epoch and fixed reservations
        // at the pool boundary. Only session setup and declarations write them.
        guard networkReady, !authorized.isEmpty || !fixed.isEmpty else { return result }
        do {
            try Task.checkCancellation()
            let snapshot = try await networks.perform(.restore(authorized))
            try epoch?.verify(snapshot)
            for request in requests {
                let owner = request.owner
                guard let required = fixed[owner.project],
                    !required.isSubset(of: snapshot.protectedSubnets[owner.project, default: []])
                else { continue }
                result[owner] = .failure(Problem("Missing subnet protection for \(owner.project)"))
            }
            for request in authorized where result[request.owner] == nil {
                let owner = request.owner
                if let lease = snapshot.leases[owner] {
                    guard snapshot.instance == lease.instance, snapshot.issues[owner] == nil,
                        request.registration?.accepts(lease) == true
                    else {
                        result[owner] = .failure(OwnershipConflict(owner: owner))
                        continue
                    }
                    result[owner] = .success(lease)
                } else {
                    let reason = snapshot.issues[owner] ?? "Network unavailable"
                    if snapshot.retryable.contains(owner) {
                        result[owner] = .failure(HostUnavailable(reason))
                    } else {
                        result[owner] = .failure(Problem(reason))
                    }
                }
            }
        } catch {
            for request in authorized { result[request.owner] = .failure(error) }
        }
        return result
    }
}
