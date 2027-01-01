import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Synchronization

package struct RecoveryPending: Error, CustomStringConvertible {
    package let transaction: TransactionID
    package var removalFailures: [String] = []
    package var retired = [RetiredDiskKey]()
    package var statuses = [ContainerStatus]()
    package var allRetired = false
    package var needsConfirmation: Bool { failure != nil }

    private let failure: String?

    package init(transaction: TransactionID, removalFailures: [String] = [], cause: Error? = nil) {
        failure = cause.map { String(describing: $0) }
        self.transaction = transaction
        self.removalFailures = removalFailures
    }

    package var description: String {
        let details = removalFailures + [failure].compactMap { $0 }
        let reason = details.isEmpty ? "" : " " + details.joined(separator: ", ")
        return "Committed \(transaction). Recovery pending." + reason
    }
}

package struct DecisionReservationFailure: Error, CustomStringConvertible {
    let cause: any Error
    package var description: String { "Cannot reserve decision retry: \(cause)" }
}

package struct NetworkRetryDeferred: Error {
    package let until: Date

    package init(until: Date) { self.until = until }
}


/// A commit consumes the reservation for the exact declaration that was
/// checked at the first external mutation, including a preceding detach.
struct NetworkCommit: ~Copyable, Sendable {
    let change: NetworkChange

    fileprivate init(_ change: NetworkChange) { self.change = change }
}


/// Constructed at the execution boundary. The storage caller cannot choose a
/// counter, retry date or replacement owner.
package struct NetworkDispatch: Sendable {
    private let source: RestorationBudget.Delivery
    private let clock: any LifecycleClock

    fileprivate init(_ source: RestorationBudget.Delivery, clock: any LifecycleClock) {
        self.source = source
        self.clock = clock
    }

    init(_ override: RetryOverride, clock: any LifecycleClock) {
        self.init(.simulated(override), clock: clock)
    }

    package var now: Date { clock.wallNow }

    package var automatic: Bool {
        switch source {
        case .automatic: true
        case .initial, .retry, .withdrawal: false
        case .simulated(let override): override.project == nil
        }
    }

    package var initialOnly: Bool {
        if case .initial = source { return true }
        return false
    }

    package func verify(_ transaction: TransactionID, project: String) throws -> WithdrawalRetry? {
        let key: DecisionRetry
        switch source {
        case .initial, .automatic, .simulated: return nil
        case .retry(let retry): key = retry
        case .withdrawal(let receipt): key = receipt.key
        }
        guard key.project == project, key.transaction == transaction else {
            throw UnknownDecision(transaction: transaction)
        }
        if case .withdrawal(let receipt) = source { return receipt }
        return nil
    }
}

package struct DecisionAttempt: Sendable {
    package enum Subject: Sendable {
        case candidate(NetworkChange?)
        case abort
    }

    package let id: TransactionID
    package let subject: Subject
    package let dispatch: NetworkDispatch
}

/// An archived abort describes a pending decision. Only a live peer
/// observation may introduce one into a previously empty journal.
package struct AbortAdoption: ~Copyable, Sendable {
    package let observation: RemoteAbort

    fileprivate init(_ observation: RemoteAbort) {
        self.observation = observation
    }
}

package struct RemoteAbort: Sendable, Codable, Equatable {
    package let declaration: ProjectID?
    package let claim: UUID
    package let id: TransactionID
    package let project: String
    package let peer: InstanceID

    fileprivate init?(_ id: TransactionID, project: String, snapshot: NetworkSnapshot) {
        guard snapshot.transactions[id] == project, snapshot.receipts[id] == nil,
            let observed = snapshot.preparations[id], observed.claim == nil
        else { return nil }
        declaration = observed.project
        claim = UUID()
        self.id = id
        self.project = project
        peer = snapshot.instance
    }
}


/// One automatic recovery may detach a retired binding before deciding.
/// Reserve once, at the first verified effect for this transaction.
private struct DecisionDispatch {
    let transaction: TransactionID?
    let abort: TransactionID?
    let delivery: NetworkDispatch

    enum Reservation: Equatable {
        case cleanup
        case commit(NetworkChange)
        case consumed
    }
    private(set) var reservations = [TransactionID: Reservation]()

    mutating func commit(
        _ change: NetworkChange,
        in storage: any NetworkDecisionJournal
    ) throws -> NetworkCommit {
        try reserve(change.id, in: storage, committing: change)
        guard try storage.committedChange(change.id) == change else {
            throw UnknownDecision(transaction: change.id)
        }
        reservations[change.id] = .consumed
        return NetworkCommit(change)
    }

    /// The same transaction retires attachments during normal dispatch
    /// and rediscovery. Never detach by service name alone.
    mutating func deliverCommit(
        _ change: NetworkChange,
        in journal: any NetworkDecisionJournal,
        using networks: any NetworkService,
        snapshot: NetworkSnapshot? = nil,
        protected: Set<Owner> = []
    ) async throws {
        let id = change.id
        if let snapshot, let peer = change.instance, peer != snapshot.instance {
            throw UnknownDecision(transaction: id)
        }

        let delivery: RetirementDelivery = snapshot == nil ? .initial : .recovery
        for (owner, binding) in try journal.retiringBindings(id, during: delivery) {
            if let snapshot, snapshot.bindings[owner] == nil { continue }
            let current = try await networks.perform(.inspect)
            guard current.instance == binding.lease.instance else { throw UnknownDecision(transaction: id) }
            guard let live = current.bindings[owner] else { continue }
            guard !protected.contains(owner), live == binding, let lease = current.leases[owner],
                lease.id == binding.lease.id, change.removing.contains(lease),
                try journal.committedChange(id) == change
            else { throw Problem("Removal attachment changed during commit") }
            try reserve(id, in: journal, committing: change)
            try await networks.perform(.detach(binding))
        }

        let permit = try commit(change, in: journal)
        try await NetworkResource(networks).commit(permit, observed: snapshot?.instance)
    }

    mutating func reserve(
        _ id: TransactionID,
        in storage: any NetworkDecisionJournal,
        committing change: NetworkChange? = nil
    ) throws {
        let binding = change.map(Reservation.commit) ?? .cleanup
        if let previous = reservations[id] {
            guard previous == binding else { throw UnknownDecision(transaction: id) }
            return
        }
        try Task.checkCancellation()
        do {
            let subject: DecisionAttempt.Subject
            if id == abort {
                guard change == nil else { throw UnknownDecision(transaction: id) }
                subject = .abort
            } else {
                guard id == transaction || change != nil else { throw UnknownDecision(transaction: id) }
                subject = .candidate(change)
            }
            try storage.reserveDecision(
                DecisionAttempt(
                    id: id,
                    subject: subject,
                    dispatch: delivery
                )
            )
        } catch let wait as NetworkRetryDeferred {
            throw wait
        } catch {
            throw DecisionReservationFailure(cause: error)
        }
        reservations[id] = binding
    }
}


package struct UnknownDecision: Error, CustomStringConvertible {
    package let transaction: TransactionID
    package let diagnostic: String?
    package init(transaction: TransactionID, diagnostic: String? = nil) {
        self.transaction = transaction
        self.diagnostic = diagnostic
    }
    package var description: String {
        "Decision unknown for \(transaction). Recovery required." + (diagnostic.map { " " + $0 } ?? "")
    }
}

/// Decisions depend on the last durable intent and on what the runtime still
/// owns. A failed controller alone is never evidence that the VM has stopped.
enum RecoveryAction: CaseIterable {
    case keep, retryStop, inspectStorage

    static func plan(_ observation: Observation, restart: RestartIntent?) throws -> Self {
        guard !observation.removing else { return .keep }
        if observation.state == .failed {
            if !observation.hasGuest { return .inspectStorage }
            if restart != nil { return .retryStop }
            if observation.prior?.manuallyStopped == true || observation.prior?.pendingCreation == true {
                return .retryStop
            }
            throw Problem("Unconfirmed VM for \(observation.owner.service). Stop it before recovery.")
        }
        return .keep
    }

    static func verify(_ observation: Observation) throws {
        guard !observation.removing, observation.prior?.pendingCreation != true,
            observation.hasGuest == (observation.published != nil),
            (observation.state == .running) == (observation.published != nil),
            !observation.hasGuest || observation.prior?.manuallyStopped == false,
            (observation.prior == nil) == (observation.state == .absent),
            [.absent, .stopped, .running, .exited].contains(observation.state)
        else { throw Problem("Unresolved lifecycle for \(observation.owner.service): \(observation.state)") }
    }
}


/// Evidence shared by every participant in a single, acknowledged transaction.
package struct ConfirmedCommit: Sendable {
    package let id: TransactionID
    let project: String

    let journal: any ProjectJournal

    fileprivate init(_ id: TransactionID, journal: any ProjectJournal) {
        self.id = id
        self.journal = journal
        project = journal.project
    }

    package func foregroundTargets(in project: String) throws -> [String: ContainerID] {
        guard self.project == project else { throw UnknownDecision(transaction: id) }
        return try journal.foregroundTargets(id)
    }

    var completion: OperationCompletion {
        OperationCompletion(project: project, id: id, committed: true)
    }
}


/// The journal compares both identity and direction inside its write transaction.
package struct OperationCompletion: Sendable {
    package let project: String
    package let id: TransactionID
    package let committed: Bool
    package fileprivate(set) var inheritedProject: ProjectID?

    fileprivate init(project: String, id: TransactionID, committed: Bool) {
        self.project = project
        self.id = id
        self.committed = committed
    }
}

package struct AbortCompletion: Sendable {
    package let project: String
    package let id: TransactionID

    fileprivate init(project: String, id: TransactionID) {
        self.project = project
        self.id = id
    }
}

/// The declaration can disappear locally before networkd receives the release.
package struct SubnetRelease: Codable, Sendable, Hashable {
    package let id: TransactionID
    package let owner: ProjectID?

    package init(id: TransactionID, owner: ProjectID?) {
        self.id = id
        self.owner = owner
    }

    package init(from decoder: Decoder) throws {
        // A legacy ID can retire an anonymous exclusion only. It never
        // identifies a live declaration with the same project name.
        if let legacy = try? decoder.singleValueContainer().decode(TransactionID.self) {
            self.init(id: legacy, owner: nil)
            return
        }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: fields.decode(TransactionID.self, forKey: .id),
            owner: fields.decodeIfPresent(ProjectID.self, forKey: .owner)
        )
    }
}

package struct ReleaseCompletion: Sendable {
    package let project: String
    package let release: SubnetRelease

    fileprivate init(project: String, release: SubnetRelease) {
        self.project = project
        self.release = release
    }
}

extension RetryOverride {
    func abort(_ id: TransactionID) -> AbortCompletion {
        AbortCompletion(project: project ?? "", id: id)
    }
    func operation(_ id: TransactionID, committed: Bool) -> OperationCompletion {
        OperationCompletion(project: project ?? "", id: id, committed: committed)
    }
    func released(_ release: SubnetRelease) -> ReleaseCompletion {
        ReleaseCompletion(project: project ?? "", release: release)
    }
}

extension SubnetRelease {
    func isResolved(_ project: String, in observed: NetworkSnapshot) -> Bool {
        observed.declarations[project] == nil && observed.protectedSubnets[project] == nil
            && !observed.transactions.values.contains(project)
            && !observed.leases.keys.contains { $0.project == project }
            && !observed.bindings.keys.contains { $0.project == project }
            && !observed.registrations.keys.contains { $0.project == project }
    }
}


/// Captured before a cold workspace acquires any live controller. A
/// delayed network observation cannot extend this set to later commands.
package struct ColdDecisions: Sendable {
    package let project: String
    private let identity: ProjectID
    private let decisions: [TransactionID: Bool]
    package let abort: TransactionID?

    private init(name: String, owner: ProjectID, inherited: [TransactionID: Bool], abort: TransactionID?) {
        self.project = name
        self.identity = owner
        self.decisions = inherited
        self.abort = abort
    }

    package func contains(_ id: TransactionID) -> Bool { decisions[id] != nil }

    fileprivate func owner(of completion: OperationCompletion) throws -> ProjectID? {
        guard let committed = decisions[completion.id] else { return nil }
        guard completion.project == project, committed == completion.committed else {
            throw Problem("Inherited transaction changed")
        }
        return identity
    }
}


@_spi(Persistence) extension ColdDecisions {
    package static func snapshot(
        project: String,
        identity: ProjectID,
        decisions: [TransactionID: Bool],
        abort: TransactionID? = nil
    ) -> Self {
        Self(name: project, owner: identity, inherited: decisions, abort: abort)
    }
}


/// Only a read by the network adapter can produce an observation. A raw
/// snapshot (including a decoded one) is a proposal until checked.
package struct NetworkInspection: Sendable {
    package let snapshot: NetworkSnapshot
    private let evidence: PeerEvidence?

    /// One reply may cover several unrelated projects. Copies of the same
    /// inspection share its consumption, even across different drivers.
    private final class PeerEvidence: Sendable {
        let source: any NetworkService
        let consumed = Mutex(Set<String>())

        init(_ source: any NetworkService) { self.source = source }
    }

    package init(proposed snapshot: NetworkSnapshot) {
        self.snapshot = snapshot
        evidence = nil
    }

    package init(inspecting networks: any NetworkService) async throws {
        snapshot = try await networks.inspect()
        evidence = PeerEvidence(networks)
    }

    fileprivate func take(
        for project: String,
        using networks: any NetworkService,
        required: Set<TransactionID>
    ) -> Bool {
        guard let evidence, (evidence.source as AnyObject) === (networks as AnyObject),
            required.allSatisfy({ snapshot.transactions[$0] != nil || snapshot.receipts[$0] != nil })
        else { return false }
        return evidence.consumed.withLock { $0.insert(project).inserted }
    }
}


/// The store binds the clock, journal and project before delivering a
/// decision. The recipient cannot substitute another journal or clock.
package struct NetworkReviewDriver: Sendable {
    private let networks: any NetworkService
    private let journal: any NetworkDecisionJournal
    private let budget: RestorationBudget
    private let clock: any LifecycleClock

    fileprivate init(
        store: any NetworkDecisionJournal,
        networks: any NetworkService,
        budget: RestorationBudget
    ) {
        journal = store
        clock = store.reviewClock
        self.networks = networks
        self.budget = budget
    }

    package var project: String { journal.project }

    package func resolve(
        _ decision: RecoveryPlanner.ProjectDecision,
        observed: NetworkSnapshot,
        protecting owners: Set<Owner>
    ) async throws -> Reconciler.NetworkConfirmation? {
        try await resolve(decision, inspection: NetworkInspection(proposed: observed), protecting: owners)
    }

    package func resolve(
        _ decision: RecoveryPlanner.ProjectDecision,
        inspection: NetworkInspection,
        protecting owners: Set<Owner>
    ) async throws -> Reconciler.NetworkConfirmation? {
        try budget.requireScope(project)
        let abort = try journal.pendingAbort()
        let target = decision.transaction ?? abort
        guard let confirmed = try await evidence(for: decision, abort: abort, inspection: inspection) else {
            return nil
        }
        return try await Reconciler.resolveNetwork(
            project: project,
            snapshot: confirmed,
            expectedAbort: abort,
            storage: journal,
            networks: networks,
            protected: owners,
            expectedCommit: decision.committed,
            transaction: decision.transaction,
            source: budget.take(.decision, for: target),
            clock: clock
        )
    }

    /// A proposed inventory is a wakeup. It cannot certify a peer receipt,
    /// invent a prepare to adopt, or settle a transaction by omission.
    private func evidence(
        for decision: RecoveryPlanner.ProjectDecision,
        abort: TransactionID?,
        inspection: NetworkInspection
    ) async throws -> NetworkSnapshot? {
        let proposed = inspection.snapshot
        let local = try journal.unconfirmedPrepare()?.transaction
        let required = Set([abort, decision.transaction, local].compactMap { $0 })
        let proposedWork = proposed.transactions.filter { $0.value == project }
        guard !required.isEmpty || !proposedWork.isEmpty else { return nil }

        // Without a local witness, even a previously unused observation
        // may predate another review that already retired the transaction.
        let ownsEveryTarget = !required.isEmpty && Set(proposedWork.keys).isSubset(of: required)
        let current =
            ownsEveryTarget && inspection.take(for: project, using: networks, required: required)
            ? proposed : try await networks.readOnlySnapshot()
        try NetworkEpoch(proposed).verify(current)
        let actual = current.transactions.filter { $0.value == project }
        for id in required.union(proposedWork.keys).union(actual.keys) {
            guard proposed.transactions[id] == current.transactions[id] else {
                throw UnknownDecision(transaction: id)
            }
            if let receipt = proposed.receipts[id], current.receipts[id] != receipt {
                throw Problem("Network receipt changed for \(id)")
            }
        }
        guard try journal.pendingAbort() == abort,
            try journal.unconfirmedPrepare()?.transaction == local
        else { throw Problem("Network decision changed during observation") }

        if let id = decision.committed {
            guard try journal.committed(id) else { throw UnknownDecision(transaction: id) }
            let change = try journal.committedChange(id)
            try RecoveryPlanner.validateDecision(change, committed: true, in: current)
        }
        if let abort, let owner = try journal.remoteAbort(abort), let receipt = current.receipts[abort] {
            guard current.instance == owner.peer, receipt.project == owner.project,
                receipt.projectID == owner.declaration, receipt.decision == .abort
            else { throw UnknownDecision(transaction: abort) }
        }
        return current
    }
}


package struct DeclarationDriver: Sendable {
    private let journal: any DeclarationJournal
    private let networks: any NetworkService
    private let clock: any LifecycleClock
    private let budget: RestorationBudget?
    package let release: SubnetRelease

    fileprivate init(
        store: any ManagedStorage,
        networks: any NetworkService,
        release: SubnetRelease,
        budget: RestorationBudget?
    ) {
        self.journal = store
        self.networks = networks
        self.clock = store.reviewClock
        self.release = release
        self.budget = budget
    }

    package func pending() throws -> Bool {
        guard let current = try journal.pendingRelease() else { return false }
        guard current == release else { throw Problem("Network retirement changed") }
        return true
    }

    package func deliver() async throws {
        try budget?.requireScope(journal.project)
        try await Reconciler.releaseSubnets(
            storage: journal,
            networks: networks,
            matching: release,
            delivery: NetworkDispatch(budget?.take(.declaration, for: release.id) ?? .initial, clock: clock)
        )
    }
}

extension ManagedStorage {
    package func networkReview(
        using networks: any NetworkService,
        budget: RestorationBudget = .automatic
    ) -> NetworkReviewDriver {
        NetworkReviewDriver(store: self, networks: networks, budget: budget)
    }

    package func initialRetirement(
        _ release: SubnetRelease,
        using networks: any NetworkService
    ) -> DeclarationDriver {
        DeclarationDriver(store: self, networks: networks, release: release, budget: nil)
    }

    package func retirement(
        _ release: SubnetRelease,
        using networks: any NetworkService,
        budget: RestorationBudget = .automatic
    ) -> DeclarationDriver {
        DeclarationDriver(store: self, networks: networks, release: release, budget: budget)
    }
}


package enum Reconciler {
    fileprivate static func releaseSubnets(
        storage: any DeclarationJournal,
        networks: any NetworkService,
        matching expected: SubnetRelease,
        delivery: NetworkDispatch
    ) async throws {
        guard let release = try storage.pendingRelease(), expected == release else {
            return
        }
        let proof = ReleaseCompletion(project: storage.project, release: release)
        if delivery.automatic {
            let snapshot = try await networks.readOnlySnapshot()
            if release.isResolved(storage.project, in: snapshot) {
                try storage.finishRelease(proof)
                return
            }
            if let owner = snapshot.declarations[storage.project], owner.id != release.owner {
                throw Problem("Network declaration owner changed")
            }
        }
        try Task.checkCancellation()
        try storage.reserveRelease(
            release,
            under: delivery
        )
        do {
            let result = try await networks.perform(.declare(storage.project, [], retiring: release.owner))
            guard release.isResolved(storage.project, in: result) else {
                throw Problem("Unconfirmed network retirement: \(storage.project)")
            }
            try storage.finishRelease(proof)
        } catch {
            throw RecoveryPending(transaction: release.id, cause: error)
        }
    }

    package static func localCommit(
        _ request: NetworkChange,
        storage: any ProjectJournal
    ) throws -> ConfirmedCommit {
        guard !request.needsNetwork, request.project == storage.project,
            try !storage.committedChange(request.id).needsNetwork
        else { throw UnknownDecision(transaction: request.id) }
        return ConfirmedCommit(request.id, journal: storage)
    }

    package struct NetworkConfirmation: Sendable {
        fileprivate let project: String
        fileprivate let transaction: TransactionID

        package func confirmed(in journal: any ProjectJournal) throws -> ConfirmedCommit {
            guard journal.project == project, try journal.committed(transaction) else {
                throw UnknownDecision(transaction: transaction)
            }
            return ConfirmedCommit(transaction, journal: journal)
        }
    }

    fileprivate static func resolveNetwork(
        project: String,
        snapshot: NetworkSnapshot,
        expectedAbort: TransactionID?,
        storage: any NetworkDecisionJournal,
        networks: any NetworkService,
        protected: Set<Owner>,
        expectedCommit: TransactionID?,
        transaction: TransactionID?,
        source: RestorationBudget.Delivery,
        clock: any LifecycleClock
    ) async throws -> NetworkConfirmation? {
        guard project == storage.project else { throw Problem("Recovery project changed") }
        var abort = try storage.pendingAbort()
        guard abort == expectedAbort else { throw Problem("Network decision owner changed") }
        var ids = Set(snapshot.transactions.filter { $0.value == project }.keys)
        if let expectedCommit { ids.insert(expectedCommit) }
        if let abort { ids.insert(abort) }
        let committed = try ids.filter { try storage.committed($0) }
        let local = try transaction ?? storage.unconfirmedPrepare()?.transaction
        let remote = ids.filter { $0 != local && $0 != abort && !committed.contains($0) }
        if let orphan = remote.first {
            guard remote.count == 1, abort == nil,
                let observation = RemoteAbort(orphan, project: project, snapshot: snapshot)
            else { throw UnknownDecision(transaction: orphan) }
            try storage.adoptRemoteAbort(AbortAdoption(observation))
            abort = orphan
        }
        let decisions = try RecoveryPlanner.network(
            project: project,
            snapshot: snapshot,
            committed: committed,
            pendingAbort: abort,
            expectedCommit: expectedCommit,
            protected: protected
        )

        var dispatch = DecisionDispatch(
            transaction: local,
            abort: abort,
            delivery: NetworkDispatch(remote.isEmpty ? source : .initial, clock: clock)
        )
        try await NetworkCoordinator.retireUnseenPrepare(in: snapshot, storage: storage, networks: networks) {
            try dispatch.reserve($0, in: storage)
        }
        for decision in decisions {
            switch decision {
            case .commit(let id):
                let change = try storage.committedChange(id)
                try await dispatch.deliverCommit(
                    change,
                    in: storage,
                    using: networks,
                    snapshot: snapshot,
                    protected: protected
                )
            case .abort(let id, let retiring):
                if let owner = try storage.remoteAbort(id) {
                    guard owner.project == project, owner.peer == snapshot.instance,
                        let prepare = snapshot.preparations[id], prepare.project == owner.declaration,
                        prepare.claim == nil || prepare.claim == owner.claim
                    else { throw UnknownDecision(transaction: id) }
                    try dispatch.reserve(id, in: storage)
                    if prepare.claim == nil {
                        try await networks.perform(
                            .claimAbort(id, owner.peer, owner.declaration, owner.claim)
                        )
                    }
                }
                for binding in retiring {
                    let current = try await networks.perform(.inspect)
                    guard current.instance == snapshot.instance,
                        try storage.pendingAbort() == id, try !storage.committed(id)
                    else { throw Problem("Abort owner changed") }
                    let owner = binding.lease.owner
                    guard current.bindings[owner] != nil else { continue }
                    guard
                        RecoveryPlanner.abandonedBindings(
                            in: current,
                            project: project,
                            abort: id,
                            protected: protected
                        ).contains(binding)
                    else { throw Problem("Attachment changed during abort") }
                    try dispatch.reserve(id, in: storage)
                    try await networks.perform(.detach(binding))
                }
                guard try !storage.committed(id) else { throw UnknownDecision(transaction: id) }
                try dispatch.reserve(id, in: storage)
                try await networks.perform(.abort(id))
            }
        }
        if let abort { try storage.finishAbort(AbortCompletion(project: project, id: abort)) }
        guard let expectedCommit else { return nil }
        guard try storage.committed(expectedCommit) else {
            throw UnknownDecision(transaction: expectedCommit)
        }
        return NetworkConfirmation(project: project, transaction: expectedCommit)
    }

    package static func finishRecovery(
        _ operations: [any ProjectOperation],
        confirmation: ConfirmedCommit?,
        storage: any ProjectJournal,
        inherited: ColdDecisions? = nil
    ) throws {
        for operation in operations {
            let change = operation.change
            var proof: OperationCompletion
            if operation.committed {
                if change.needsNetwork {
                    guard let confirmation, confirmation.id == change.id,
                        confirmation.project == change.project
                    else { throw UnknownDecision(transaction: change.id) }
                    proof = confirmation.completion
                } else {
                    proof = try localCommit(change, storage: storage).completion
                }
            } else {
                proof = OperationCompletion(project: change.project, id: change.id, committed: false)
            }
            proof.inheritedProject = try inherited?.owner(of: proof)
            try storage.finish(proof)
        }
    }


    static func cancel(
        _ proof: WithdrawalSettlement,
        storage: any ProjectJournal,
        networks: any NetworkService
    ) async throws {
        let id = proof.transaction
        switch try storage.activationDecision(id) {
        case .committed: throw RecoveryPending(transaction: id)
        case .unknown: throw UnknownDecision(transaction: id)
        case .abortable: break
        }

        guard try storage.settleWithdrawal(proof) == .remote else { return }
        try await drainAbort(matching: id, storage: storage, networks: networks, origin: .cancellation)
    }

    static func drainAbort(
        matching id: TransactionID,
        storage: any ProjectJournal,
        networks: any NetworkService,
        budget: RestorationBudget = .automatic
    ) async throws {
        try budget.requireScope(storage.project)
        try await drainAbort(matching: id, storage: storage, networks: networks, origin: .observation(budget))
    }

    private enum AbortOrigin {
        case cancellation
        case observation(RestorationBudget)
    }

    private static func drainAbort(
        matching id: TransactionID,
        storage: any ProjectJournal,
        networks: any NetworkService,
        origin: AbortOrigin
    ) async throws {
        guard let pending = try storage.pendingAbort() else { return }
        guard pending == id else { throw UnknownDecision(transaction: pending) }
        let inspection = try await NetworkInspection(inspecting: networks)
        let state = inspection.snapshot
        guard state.receipts[id]?.decision != .commit else {
            throw Problem("Cannot abort committed transaction \(id)")
        }

        let budget: RestorationBudget?
        switch origin {
        case .observation(let window): budget = window
        case .cancellation: budget = try storage.remoteAbort(id) == nil ? nil : .automatic
        }
        if let budget {
            let review = NetworkReviewDriver(store: storage, networks: networks, budget: budget)
            _ = try await review.resolve(.abort(id), inspection: inspection, protecting: [])
            return
        }

        // Cancellation may reserve the first send only. A subsequent
        // observation always uses the persisted automatic window.
        var dispatch = DecisionDispatch(
            transaction: nil,
            abort: id,
            delivery: NetworkDispatch(.initial, clock: storage.reviewClock)
        )
        try await NetworkCoordinator.retireUnseenPrepare(in: state, storage: storage, networks: networks) {
            try dispatch.reserve($0, in: storage)
        }
        if let project = state.transactions[id] {
            guard project == storage.project else { throw Problem("Network transaction owner changed") }
            try dispatch.reserve(id, in: storage)
            try await networks.perform(.abort(id))
        }
        try storage.finishAbort(AbortCompletion(project: storage.project, id: id))
        if let notice = try? storage.pendingAcknowledgements().first(where: { $0.transaction == id }) {
            await NetworkCoordinator.notify(notice, storage: storage, networks: networks)
        }
    }

    @discardableResult
    static func commit(
        _ request: NetworkChange,
        storage: any ProjectJournal,
        networks: any NetworkService,
        budget: RestorationBudget = .automatic
    ) async throws -> ConfirmedCommit {
        try budget.requireScope(request.project)
        let decision = try CommittedChange(request, storage: storage)
        let receipt = try await decision.confirm(using: networks, budget: budget)
        try await decision.finish(receipt, using: networks)
        return receipt
    }
}


/// The decision permits adoption. Only ConfirmedCommit can open publication.
@Receipt
struct ActivationCommit: Sendable {
    let project: String
    let id: TransactionID
}


package struct CommittedChange: ~Copyable {
    var activationCommit: ActivationCommit {
        ActivationCommit(project: request.project, id: request.id)
    }

    let request: NetworkChange
    let storage: any ProjectJournal

    package init(_ request: NetworkChange, storage: any ProjectJournal) throws {
        let saved = try storage.committedChange(request.id)
        guard saved.project == storage.project, request.project == saved.project,
            request.needsNetwork == saved.needsNetwork, request.desired?.id == saved.desired?.id
        else { throw UnknownDecision(transaction: request.id) }
        self.request = saved
        self.storage = storage
    }

    package consuming func complete(
        using networks: any NetworkService
    ) async throws -> ConfirmedCommit {
        let confirmation = try await confirm(using: networks)
        try await finish(confirmation, using: networks)
        return confirmation
    }

    package consuming func finish(
        _ confirmation: ConfirmedCommit,
        using networks: any NetworkService
    ) async throws {
        guard confirmation.id == request.id, confirmation.project == request.project else {
            throw UnknownDecision(transaction: request.id)
        }
        do { try storage.finish(confirmation.completion) } catch {
            throw RecoveryPending(transaction: confirmation.id, cause: error)
        }
        await acknowledge(using: networks)
    }

    package func confirm(
        using networks: any NetworkService,
        budget: RestorationBudget = .automatic
    ) async throws -> ConfirmedCommit {
        try budget.requireScope(request.project)
        let id = request.id
        do {
            if request.needsNetwork {
                var dispatch = DecisionDispatch(
                    transaction: id,
                    abort: nil,
                    delivery: NetworkDispatch(
                        budget.isAutomatic ? .initial : try budget.take(.decision, for: id),
                        clock: storage.reviewClock
                    )
                )
                let change = try storage.committedChange(id)
                guard change.desired?.id == request.desired?.id else {
                    throw UnknownDecision(transaction: id)
                }
                try await dispatch.deliverCommit(change, in: storage, using: networks)
            }
            return ConfirmedCommit(id, journal: storage)
        } catch {
            throw RecoveryPending(transaction: id, cause: error)
        }
    }

    package consuming func acknowledge(using networks: any NetworkService) async {
        guard let instance = request.instance else { return }
        let notice = PendingAcknowledgement(instance: instance, transaction: request.id)
        await NetworkCoordinator.notify(notice, storage: storage, networks: networks)
    }
}


/// Only a confirmed project decision may ask the network owner to commit.
/// The project retains publication, retirement and acknowledgement authority.
package struct CommitObservation: ResourceReconciliation {
    private let request: NetworkChange
    private let storage: any ProjectJournal
    private let networks: any NetworkService
    private var receipt: ConfirmedCommit?

    package init(
        _ request: NetworkChange,
        storage: any ProjectJournal,
        networks: any NetworkService
    ) {
        self.request = request
        self.storage = storage
        self.networks = networks
    }

    package func nextProposal() -> TransactionID? { receipt == nil ? request.id : nil }

    package mutating func apply(_ id: TransactionID) async throws {
        guard id == nextProposal() else { throw UnknownDecision(transaction: id) }
        let committed = try CommittedChange(request, storage: storage)
        receipt = try await committed.confirm(using: networks)
    }

    package func resolve() throws -> ConfirmedCommit {
        guard let receipt else { throw UnknownDecision(transaction: request.id) }
        return receipt
    }
}
