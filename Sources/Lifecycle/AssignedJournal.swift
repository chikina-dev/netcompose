import Domain
import Foundation
import NetworkAPI

/// A candidate can change only its own transaction. The underlying store
/// also implements intake, stop and allocation, none of which escape here.
struct AssignedJournal: ProjectJournal {
    private let transaction: TransactionID
    private let assignment: UUID
    private let storage: any ProjectJournal

    init(_ transaction: TransactionID, assignment: UUID, storage: any ProjectJournal) {
        self.transaction = transaction
        self.assignment = assignment
        self.storage = storage
    }

    var project: String { storage.project }
    var reviewClock: any LifecycleClock { storage.reviewClock }

    private func require(_ id: TransactionID) throws {
        guard transaction == id else { throw UnknownDecision(transaction: id) }
    }

    private func require(_ snapshot: CandidateSnapshot) throws {
        try require(snapshot.request.id)
        guard snapshot.intent.deliveryOwner == assignment else { throw Problem("Foreign candidate writer") }
    }

    func candidate(_ id: TransactionID) throws -> CandidateSnapshot {
        try require(id)
        let snapshot = try storage.candidate(id)
        try require(snapshot)
        return snapshot
    }

    func record(
        _ observation: ResourceObservation,
        from writer: CandidateWriter,
        against snapshot: CandidateSnapshot
    ) throws {
        try require(snapshot)
        try storage.record(observation, from: writer, against: snapshot)
    }

    func resolveImages(
        _ images: [String: BootConfig],
        against snapshot: CandidateSnapshot
    ) throws -> ProjectIntent {
        try require(snapshot)
        return try storage.resolveImages(images, against: snapshot)
    }

    func verifiedImageReads(_ id: TransactionID, request: UUID) throws -> Bool {
        try require(id)
        return try storage.verifiedImageReads(id, request: request)
    }

    func decide(_ proposal: borrowing ProjectDecision) throws {
        try require(proposal.snapshot)
        try storage.decide(proposal)
    }

    func observeService(
        _ target: CandidateMember,
        candidate: TransactionID,
        request: UUID?
    ) throws -> ServiceObservation {
        try require(candidate)
        return try storage.observeService(target, candidate: candidate, request: request)
    }

    func hasUnsettledMember(_ target: ContainerID) throws -> Bool {
        try storage.hasUnsettledMember(target)
    }

    func foregroundTargets(_ id: TransactionID) throws -> [String: ContainerID] {
        try require(id)
        return try storage.foregroundTargets(id)
    }

    func committedRemoval(_ id: TransactionID) throws -> (ProjectID, [String: ContainerID]) {
        try require(id)
        return try storage.committedRemoval(id)
    }

    func activationDecision(_ id: TransactionID) throws -> ActivationDecision {
        try require(id)
        return try storage.activationDecision(id)
    }

    func publish(_ proof: PublicationProof) throws {
        try require(proof.decision.id)
        try storage.publish(proof)
    }

    func finish(_ proof: OperationCompletion) throws {
        try require(proof.id)
        try storage.finish(proof)
    }


    func beginWithdrawal(_ permit: borrowing WithdrawalPermit, failure: String?) throws {
        try require(permit.transaction)
        try storage.beginWithdrawal(permit, failure: failure)
    }

    func checkWithdrawal(_ id: TransactionID, owner: Owner) throws {
        try require(id)
        try storage.checkWithdrawal(id, owner: owner)
    }

    func isWithdrawing(_ candidate: CandidateSnapshot) throws -> Bool {
        try require(candidate)
        return try storage.isWithdrawing(candidate)
    }

    func settleWithdrawal(_ proof: WithdrawalSettlement) throws -> WithdrawalDisposition {
        guard let candidate = proof.candidate else { throw UnknownDecision(transaction: proof.transaction) }
        try require(candidate)
        return try storage.settleWithdrawal(proof)
    }


    func bindNetwork(_ reservation: PrepareReservation) throws {
        try require(reservation.request.id)
        guard reservation.writer != nil else { throw Problem("Missing network writer") }
        try storage.bindNetwork(reservation)
    }

    func reserveDecision(_ attempt: DecisionAttempt) throws {
        try require(attempt.id)
        try storage.reserveDecision(attempt)
    }

    func adoptRemoteAbort(_ adoption: consuming AbortAdoption) throws {
        throw Problem("A live candidate cannot adopt an orphaned prepare")
    }

    func remoteAbort(_ id: TransactionID) throws -> RemoteAbort? {
        try require(id)
        return try storage.remoteAbort(id)
    }

    func retiringBindings(
        _ id: TransactionID,
        during delivery: RetirementDelivery
    ) throws -> [Owner: NetworkBinding] {
        try require(id)
        return try storage.retiringBindings(id, during: delivery)
    }

    func pendingAbort() throws -> TransactionID? { try storage.pendingAbort() }

    func unconfirmedPrepare() throws -> PrepareTarget? { try storage.unconfirmedPrepare() }

    func finishAbort(_ proof: AbortCompletion) throws {
        try require(proof.id)
        try storage.finishAbort(proof)
    }

    func committed(_ id: TransactionID) throws -> Bool {
        try require(id)
        return try storage.committed(id)
    }

    func committedChange(_ id: TransactionID) throws -> NetworkChange {
        try require(id)
        return try storage.committedChange(id)
    }

    func acknowledge(_ proof: DeliveredNotice) throws {
        try require(proof.receipt.transaction)
        try storage.acknowledge(proof)
    }

    func acknowledgementInventory() throws -> AcknowledgementInventory {
        var inventory = try storage.acknowledgementInventory()
        inventory.pending.removeAll { $0.transaction != transaction }
        return inventory
    }

    func hasPendingAcknowledgement(_ notice: PendingAcknowledgement) throws -> Bool {
        try require(notice.transaction)
        return try storage.hasPendingAcknowledgement(notice)
    }
}
