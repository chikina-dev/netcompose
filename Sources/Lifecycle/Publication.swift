import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Synchronization

package enum ActivationDecision: Sendable {
    case committed, abortable, unknown
}


/// Readers can suspend between controllers. Registration, withdrawal and
/// exposure invalidate the whole read, including rows collected before a
/// new group existed. No lock is held while asking a controller for status.
package final class ProjectPublications: Sendable {
    package init() {}

    private struct State {
        var revision: UInt64 = 0
        var preparing = [String: TransactionID]()
        var stopping = Set<VMGeneration>()
    }

    private let state = Mutex(State())

    package func membershipChanged() {
        state.withLock { $0.revision &+= 1 }
    }

    /// Close the selected generations in one publication revision. Keep
    /// their published logs and existing relays until their owners retire.
    func stop(_ generations: [VMGeneration]) {
        state.withLock { state in
            let previous = state.stopping.count
            state.stopping.formUnion(generations)
            if state.stopping.count != previous { state.revision &+= 1 }
        }
    }

    func isStopping(_ generation: VMGeneration) -> Bool {
        state.withLock { $0.stopping.contains(generation) }
    }

    func retire(_ generation: VMGeneration) {
        state.withLock { state in
            if state.stopping.remove(generation) != nil { state.revision &+= 1 }
        }
    }

    func isPreparing(_ service: String) -> Bool {
        state.withLock { $0.preparing[service] != nil }
    }

    fileprivate func begin(_ transaction: TransactionID, owners: Set<Owner>) {
        guard !owners.isEmpty else { return }
        state.withLock { state in
            for owner in owners { state.preparing[owner.service] = transaction }
            state.revision &+= 1
        }
    }

    fileprivate func finish(_ transaction: TransactionID, expose: (() -> Void)? = nil) {
        state.withLock { state in
            guard expose != nil || state.preparing.values.contains(transaction) else { return }
            expose?()
            state.preparing = state.preparing.filter { $0.value != transaction }
            state.revision &+= 1
        }
    }

    package func read(
        isolation: isolated (any Actor)? = #isolation,
        _ collect: () async throws -> [ContainerStatus]
    ) async rethrows -> [ContainerStatus] {
        while true {
            let before = state.withLock { $0 }
            let rows = try await collect()
            guard state.withLock({ $0.revision == before.revision }) else { continue }
            return rows.compactMap { row in
                if before.preparing[row.service] != nil { return row.starting }
                return row.state == .absent ? nil : row
            }
        }
    }
}


/// The only producer is the batch verifier. The store compares these
/// observations to its own participant list, including missing members.
package struct PublicationProof: Sendable {
    package enum Guest: Sendable { case running, exited, stopped }
    package enum Disposition: Sendable { case retain, finish }

    package struct Member: Sendable {
        package let id: ContainerID
        package let attempt: UUID
        package let state: Guest
    }

    package let decision: OperationCompletion
    package let members: [String: Member]
    package let disposition: Disposition

    fileprivate init(
        _ confirmation: ConfirmedCommit,
        evidence: [ActivationEvidence],
        disposition: Disposition
    ) throws {
        var targets = [String: Member]()
        for proof in evidence {
            let service = proof.owner.service
            guard proof.owner.project == confirmation.project, targets[service] == nil else {
                throw Problem("Duplicate or foreign publication participant")
            }
            targets[service] = Member(
                id: proof.generation.container,
                attempt: proof.generation.attempt,
                state: proof.state
            )
        }
        decision = confirmation.completion
        members = targets
        self.disposition = disposition
    }
}


/// All gates for an up share one visibility bit. Each independent service
/// and each policy launch has its own batch.
package final class BatchPublication: Sendable {
    private struct State {
        var members = [Owner: VMGeneration]()
        var networkRequired = false
        enum Phase { case collecting, sealed, published }
        var phase = Phase.collecting
    }

    private let state = Mutex(State())
    let transaction: TransactionID

    let project: ProjectPublications
    private let participants: Set<Owner>?

    package init(
        transaction: TransactionID,
        project: ProjectPublications = ProjectPublications(),
        participants: Set<Owner>? = nil
    ) {
        self.transaction = transaction
        self.project = project
        self.participants = participants
    }

    package func beginPreparation() {
        if let participants { project.begin(transaction, owners: participants) }
    }

    package func endPreparation() {
        if participants != nil { project.finish(transaction) }
    }

    var isPublished: Bool { state.withLock { $0.phase == .published } }
    var networkRequired: Bool { state.withLock { $0.networkRequired } }

    func enroll(_ owner: Owner, generation: VMGeneration, connected: Bool) throws {
        try state.withLock { value in
            guard participants?.contains(owner) != false else {
                throw Problem("Foreign activation participant")
            }
            guard value.phase == .collecting, value.members[owner] == nil else {
                throw Problem("Duplicate activation participant")
            }
            value.members[owner] = generation
            value.networkRequired = value.networkRequired || connected
        }
    }

    private struct VerifiedGroup {
        let gate: BatchPublication

        func expose() {
            gate.project.finish(gate.transaction) {
                gate.state.withLock { $0.phase = .published }
            }
        }
    }

    private func verify(_ evidence: [ActivationEvidence]) throws -> VerifiedGroup {
        try state.withLock { value in
            if let participants, Set(value.members.keys) != participants {
                throw Problem("Incomplete activation group")
            }
            var remaining = value.members
            guard !remaining.isEmpty else { throw Problem("Empty publication") }
            for proof in evidence {
                guard proof.publication.batch === self,
                    remaining.removeValue(forKey: proof.owner) == proof.generation
                else { throw Problem("Stale publication evidence") }
            }
            guard remaining.isEmpty else { throw Problem("Missing activation participant") }
            if value.phase == .collecting { value.phase = .sealed }
            return VerifiedGroup(gate: self)
        }
    }


    package func holdUndecided(_ work: [Work], started: [Work]) async {
        for item in started { await item.controller.awaitLaunchDecision(transaction) }
        for item in work where item.change.steps.contains(.remove) {
            if let id = item.change.prior?.id {
                await item.controller.awaitRemoval(transaction, matching: id)
            }
        }
    }

    /// Callers hold the participants' mutation slots. A failed service must
    /// not hide an independently verified restart in a different batch.
    static func publishCommitted(
        _ confirmation: ConfirmedCommit,
        among controllers: [Controller],
        networks: any NetworkService,
        disposition: PublicationProof.Disposition = .retain
    ) async throws {
        var groups = [ObjectIdentifier: (BatchPublication, [Controller])]()
        for controller in controllers {
            guard let gate = await controller.unpublished(for: confirmation.id) else { continue }
            groups[ObjectIdentifier(gate), default: (gate, [])].1.append(controller)
        }

        var verified = [VerifiedGroup]()
        var observations = [ActivationEvidence]()
        var failures = [String]()
        for (gate, members) in groups.values {
            do {
                let network = try await observeConnections(of: members, using: networks)
                var evidence = [ActivationEvidence]()
                for member in members {
                    let proof = try await member.evidence(for: confirmation, network: network)
                    evidence.append(proof)
                }
                verified.append(try gate.verify(evidence))
                observations += evidence
            } catch { failures.append(String(describing: error)) }
        }
        // Finish the durable operation before making a successful batch visible.
        // A partial service restart keeps its journal for the other services.
        if !verified.isEmpty || failures.isEmpty {
            let proof = try PublicationProof(
                confirmation,
                evidence: observations,
                disposition: failures.isEmpty ? disposition : .retain
            )
            try Self.withCurrentEvidence(observations) {
                try confirmation.journal.publish(proof)
                for group in verified { group.expose() }
            }
        }
        if !failures.isEmpty { throw Problem(failures.joined(separator: ". ")) }
    }

    /// Other participants can suspend after the first observation. Do
    /// not publish a running proof across a subsequently observed exit.
    private static func withCurrentEvidence(
        _ evidence: [ActivationEvidence],
        _ publish: () throws -> Void
    ) throws {
        let running = evidence.filter { $0.state == .running }
        try LaunchScope.withStableExecutions(running.map(\.scope)) {
            for proof in running where proof.publication.runningGeneration != proof.generation {
                throw Problem("Guest exited before publication: \(proof.owner.service)")
            }
            try publish()
        }
    }

    private static func observeConnections(
        of members: [Controller],
        using networks: any NetworkService
    ) async throws -> NetworkSnapshot? {
        for member in members where await member.needsPublicationNetwork {
            // Retry only the read. Never replay VM creation to obtain proof.
            do { return try await networks.perform(.inspect) } catch {
                return try await networks.perform(.inspect)
            }
        }
        return nil
    }

    func adoptReplacement(_ proof: ActivationEvidence, using intake: any RestartIntake) throws {
        let transfer = try RestartAdoption(proof)
        guard participants == nil, transaction == transfer.candidate else {
            throw Problem("Cannot transfer a group publication")
        }
        _ = try verify([proof])
        try Self.withCurrentEvidence([proof]) {
            try intake.adoptReplacement(transfer)
            project.finish(transaction) { proof.publication.didTransfer(transfer.decision) }
        }
    }

    func publishIndependent(_ proof: ActivationEvidence) throws {
        let group = try verify([proof])
        try Self.withCurrentEvidence([proof]) { group.expose() }
    }
}


public final class LaunchPublication: Sendable {
    let batch: BatchPublication
    // The gate outlives execution. Bind once without retaining its owner.
    private struct Source: Sendable {
        weak var value: DependencySource?
    }
    private let source = Mutex<Source?>(nil)

    func bind(_ availability: DependencySource) throws {
        try source.withLock { current in
            guard current == nil else { throw Problem("Publication already bound to a VM") }
            current = Source(value: availability)
        }
    }

    fileprivate var runningGeneration: VMGeneration? {
        source.withLock { $0?.value }?.runningGeneration(for: self)
    }

    package var acceptsConnections: Bool { isPublished && runningGeneration != nil }

    private enum Ownership {
        case candidate
        case transferred(TransactionID)
        case withdrawn
    }
    private let ownership = Mutex(Ownership.candidate)

    package init(_ batch: BatchPublication) { self.batch = batch }

    package var transaction: TransactionID {
        ownership.withLock {
            if case .transferred(let id) = $0 { return id }
            return batch.transaction
        }
    }

    var outcome: ActivationLifecycle.Outcome {
        switch ownership.withLock({ $0 }) {
        case .candidate: batch.isPublished ? .published : .pending
        case .transferred: .published
        case .withdrawn: .rolledBack
        }
    }

    public var isPublished: Bool { outcome == .published }

    fileprivate func didTransfer(_ decision: TransactionID) {
        ownership.withLock { $0 = .transferred(decision) }
    }

    fileprivate func didWithdraw() {
        ownership.withLock { $0 = .withdrawn }
    }
}


struct Activation {
    let publication: LaunchPublication
    private var decision = ActivationLifecycle.staged

    /// The group gate is the publication fact for every generation. An
    /// exit delivered after exposure cannot race a second per-member write.
    var phase: ActivationLifecycle {
        decision == .committed && publication.isPublished ? .published : decision
    }
    private struct Dispatch {
        let generation: VMGeneration
        let admission: LaunchAdmission
    }

    private var dispatch: Dispatch?
    var generation: VMGeneration? { dispatch?.generation }
    var admission: LaunchAdmission? { dispatch?.admission }
    var grant: LaunchRollback?
    var explicitRestart = false
    var restoredHistory: RestartHistory?
    let independent: Bool

    init(_ publication: LaunchPublication, grant: LaunchRollback? = nil) {
        self.publication = publication
        self.grant = grant
        independent = grant == nil
    }

    var transaction: TransactionID { publication.transaction }

    mutating func enroll(
        _ owner: Owner,
        generation: VMGeneration,
        admission: LaunchAdmission,
        connected: Bool
    ) throws {
        guard phase == .staged, self.generation == nil else { throw Problem("Activation already dispatched") }
        try publication.batch.enroll(owner, generation: generation, connected: connected)
        dispatch = Dispatch(generation: generation, admission: admission)
        grant?.attempt = generation.attempt
    }

    mutating func hold() {
        if phase == .staged { try? decision.apply(.loseDecision) }
    }

    mutating func commit() throws {
        try decision.apply(.commit)
        grant = nil
    }

    mutating func beginRollback(resident: UUID?, stored: ContainerID?, lease: UUID?) throws -> LaunchRollback
    {
        guard let grant, grant.transaction == transaction else { throw Problem("Missing rollback authority") }
        try grant.validate(resident: resident, stored: stored, lease: lease)
        try decision.apply(.abort)
        return grant
    }

    mutating func rolledBack() throws {
        try decision.apply(.retire)
        publication.didWithdraw()
        grant = nil
    }

    enum Absence {
        case notDispatched(LaunchPublication)
        case retired(StoppedVM)
    }

    /// Before transfer to the decision owner, the dispatcher may withdraw
    /// only its own failed attempt. Transactional launches owe compensation.
    func withdrawIfUnpublished(_ evidence: Absence) -> Bool {
        guard phase == .staged, publication.outcome == .pending,
            grant?.requiresCompensation != true
        else { return false }
        switch evidence {
        case .notDispatched(let gate):
            guard publication === gate, generation == nil else { return false }
        case .retired(let receipt):
            guard generation == receipt.generation else { return false }
        }
        publication.didWithdraw()
        return true
    }

}


/// Only effects owned by this attempt may be compensated. The durable start
/// intent changes atomically at commit, so it is never part of this authority.
struct LaunchRollback {
    @CaseKind
    enum Disk {
        case unchanged
        case preparing
        case created(ContainerID)
        case checkpointed(ContainerID)

        func validate(_ stored: ContainerID?) throws {
            switch self {
            case .unchanged: return
            case .preparing:
                guard stored == nil else { throw Problem("Unexpected storage during creation") }
            case .created(let id), .checkpointed(let id):
                guard stored == id else { throw Problem("Launch storage changed") }
            }
        }
    }

    let transaction: TransactionID
    let requiresCompensation: Bool
    let replacesGuest: Bool
    let preservesRestoration: Bool
    private let prior: ContainerID?
    var disk: Disk = .unchanged
    var attempt: UUID?
    private(set) var allocation: UUID?
    private(set) var previousExit: ExitSnapshot?

    init(transaction: TransactionID, change: Change, allocation: Lease?) {
        self.transaction = transaction
        prior = change.prior?.id
        requiresCompensation = change.action != .restart
        replacesGuest = change.stopBeforeStart
        preservesRestoration = change.action == .up
        previousExit = preservesRestoration ? change.exit : nil
        self.allocation = allocation?.id
    }

    mutating func supersedeWithStop() {
        previousExit = nil
        allocation = nil
    }

    func validate(resident: UUID?, stored: ContainerID?, lease: UUID?) throws {
        try disk.validate(stored)
        if let prior, prior != stored { throw Problem("Launch owner changed") }
        if let resident, resident != attempt { throw Problem("Launch guest changed") }
        if let allocation, let lease, lease != allocation { throw Problem("Launch allocation changed") }
    }
}


/// A committed batch can lose its foreground attachment before exposure.
/// The receipt still names exactly the original committed targets.
package struct UnpublishedCommit: Error, CustomStringConvertible {
    package let confirmation: ConfirmedCommit
    let cause: any Error

    package var description: String { String(describing: cause) }
}

package struct PublicationResources: ResourceReconciliation {
    package enum Proposal: Sendable {
        case adopt(Owner)
        case confirmNetwork
    }

    let request: NetworkChange
    let members: [Controller]
    let storage: any ProjectJournal
    let networks: any NetworkService
    let queue: ResourceQueue
    private var requested: ResourceResult<ConfirmedCommit>?
    private var confirmation: ConfirmedCommit?

    package init(
        request: NetworkChange,
        members: [Controller],
        storage: any ProjectJournal,
        networks: any NetworkService,
        queue: ResourceQueue
    ) {
        self.queue = queue
        self.request = request
        self.members = members
        self.storage = storage
        self.networks = networks
    }

    package func nextProposal() async throws -> Proposal? {
        for member in members where try await member.requiresAdoption(request.id) {
            return .adopt(member.owner)
        }
        return confirmation == nil ? .confirmNetwork : nil
    }

    package func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        guard case .confirmNetwork = proposal, let requested else { return [] }
        return await queue.pending([requested])
    }

    package mutating func apply(_ proposal: Proposal) async throws {
        do { try await accept(proposal) } catch {
            for member in members { await member.awaitLaunchDecision(request.id) }
            throw error as? RecoveryPending ?? RecoveryPending(transaction: request.id, cause: error)
        }
    }

    private mutating func accept(_ proposal: Proposal) async throws {
        let committed = try CommittedChange(request, storage: storage)
        switch proposal {
        case .adopt(let owner):
            guard let member = members.first(where: { $0.owner == owner }) else {
                throw Problem("Missing committed participant")
            }
            let proof = committed.activationCommit
            try await Controller.withMutations([member]) { slots in
                try await member.commitLaunch(proof, using: slots.permit(for: member))
            }
        case .confirmNetwork:
            if let requested {
                guard let response = await requested.observation() else { return }
                confirmation = try response.get()
            } else {
                let owner = CommitObservation(
                    request,
                    storage: storage,
                    networks: networks
                )
                requested = try await queue.submit(owner, as: .networkDecision(request.id))
            }
        }
    }

    package func resolve() async throws {
        guard let confirmation else { throw UnknownDecision(transaction: request.id) }
        let committed = try CommittedChange(request, storage: storage)
        do {
            try await Controller.publishBatch(
                confirmation,
                among: members,
                networks: networks,
                disposition: .finish
            )
        } catch {
            throw UnpublishedCommit(confirmation: confirmation, cause: error)
        }
        await committed.acknowledge(using: networks)
    }
}
