import Domain
import Foundation
import NetworkAPI

/// The network owner signs only the original transaction, after checking
/// that the local abort has been retired. This is not a deletion grant.
package struct WithdrawalConfirmation: Sendable {
    package let key: DecisionRetry

    fileprivate init(_ key: DecisionRetry) { self.key = key }
}


/// Both a periodic scan and a registered withdrawal wake the same peer
/// transaction. Only the execution side can redeem a live registration.
package enum PeerDecisionSource: Sendable {
    case automatic
    case registered(DecisionRegistration, DecisionDelivery)
}

extension ManagedStorage {
    /// The caller can only enqueue a review of the named transaction.
    /// It cannot run an individual step or manufacture a completion.
    package func reviewPeerDecision(
        _ id: TransactionID,
        source: PeerDecisionSource,
        inspection: NetworkInspection,
        protecting owners: Set<Owner>,
        using networks: any NetworkService,
        on queue: ResourceQueue
    ) async throws -> WithdrawalConfirmation? {
        let review = PeerDecisionReview(
            transaction: id,
            journal: self,
            networks: networks,
            inspection: inspection,
            protected: owners,
            source: source
        )
        return try await review.converge(on: queue, as: .networkDecision(id))
    }
}

private struct PeerDecisionReview: ResourceReconciliation {
    let transaction: TransactionID
    let journal: any ManagedStorage
    let networks: any NetworkService
    let inspection: NetworkInspection
    private var snapshot: NetworkSnapshot { inspection.snapshot }
    let protected: Set<Owner>
    let source: PeerDecisionSource
    private(set) var finished = false

    func nextProposal() -> TransactionID? { finished ? nil : transaction }

    mutating func apply(_ id: TransactionID) async throws {
        guard nextProposal() == id else { throw UnknownDecision(transaction: id) }
        try Task.checkCancellation()
        let project = journal.project
        let inherited = try journal.ownsRemoteAbort(id)
        let exclusive = !snapshot.transactions.contains { $0.value == project && $0.key != id }
        guard exclusive, try journal.outstandingOperations().isEmpty,
            inherited || snapshot.transactions[id] == project
        else {
            if case .registered = source { throw UnknownDecision(transaction: id) }
            finished = true
            return
        }

        let budget: RestorationBudget
        switch source {
        case .automatic:
            budget = .automatic
        case .registered(let registration, let delivery):
            guard registration.key.project == project, registration.key.transaction == id, inherited
            else { throw UnknownDecision(transaction: id) }
            let (owner, permission) = try delivery.withdrawal(registration)
            guard try journal.remoteAbort(id) == owner else { throw UnknownDecision(transaction: id) }
            budget = permission
        }
        defer { budget.closeDecision() }

        let driver = journal.networkReview(using: networks, budget: budget)
        _ = try await driver.resolve(
            inherited ? .abort(id) : .idle,
            inspection: inspection,
            protecting: protected
        )
        await NetworkCoordinator.deliverNotices(for: snapshot.instance, storage: journal, networks: networks)
        finished = true
    }

    func resolve() throws -> WithdrawalConfirmation? {
        guard finished else { throw UnknownDecision(transaction: transaction) }
        guard case .registered(let registration, _) = source else { return nil }
        guard try journal.pendingAbort() == nil else { throw UnknownDecision(transaction: transaction) }
        return WithdrawalConfirmation(registration.key)
    }
}
