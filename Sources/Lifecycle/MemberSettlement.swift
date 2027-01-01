import Domain
import Foundation

enum WithdrawalEffect: Sendable {
    case retireVM
    case release(AllocationRelease)
    case reclaim
}

/// The project decision or a durable per-member rejection owns the repair.
/// Every delivery borrows a fresh mutation slot and checks the same owner.
package struct MemberSettlement: Sendable {
    enum Replacement: Sendable {
        case settled
        case returnAllocation(AllocationRelease)
        case launch(Controller.IndependentDemand)
    }

    private enum Work: Sendable {
        case inspect
        case withdrawal(allocationObserved: Bool)
        case release(AllocationRelease)
        case disk
        case replacement(Controller.IndependentDemand)
    }

    private let controller: Controller
    private let transaction: TransactionID
    private let replacing: Bool
    private let target: CandidateMember?
    private var work = Work.inspect
    private var resolved: Controller.Withdrawal?

    package init(_ member: Controller, in snapshot: CandidateSnapshot) throws {
        let name = member.owner.service
        guard snapshot.request.project == member.owner.project, let status = snapshot.status.members[name],
            snapshot.decision == .withdrawing || (snapshot.decision == .open && status.needsSettlement)
        else { throw Problem("No authority to settle member") }
        controller = member
        transaction = snapshot.request.id
        replacing = status.replaced
        target = status.target
    }

    init(inherited member: Controller, id: TransactionID, replacing: Bool) {
        controller = member
        transaction = id
        self.replacing = replacing
        target = nil
    }

    package var nextKey: ResourceKey? {
        guard let target, let observation = nextProposal() else { return nil }
        switch observation.resource {
        case .container: return .container(transaction, target)
        case .allocation: return .allocation(transaction, target)
        case .disk: return .disk(transaction, target)
        }
    }

    package mutating func deliver(_ key: ResourceKey) async throws -> Controller.Withdrawal? {
        guard key == nextKey, let proposal = nextProposal() else { throw Problem("Stale settlement key") }
        try await apply(proposal)
        return resolved
    }

    private mutating func reconcile() async throws -> Controller.Withdrawal? {
        let controller = controller
        let id = transaction
        // The initial claim is idempotent when no grant remains. A stale
        // notification cannot require a decision from a retired journal.
        if case .inspect = work, !replacing {
            let claimed = try await Controller.withMutations([controller]) { slots in
                try await controller.claimWithdrawal(id, permit: slots.permit(for: controller))
            }
            guard claimed else { return .complete }
            work = .withdrawal(allocationObserved: false)
            return nil
        }
        try controller.journal.checkWithdrawal(id, owner: controller.owner)
        switch work {
        case .inspect:
            let demand = try await Controller.withMutations([controller]) { slots in
                try await controller.replacementDemand(for: id, using: slots.permit(for: controller))
            }
            switch demand {
            case .settled: return .complete
            case .returnAllocation(let claim): work = .release(claim)
            case .launch(let request): work = .replacement(request)
            }
        case .withdrawal(let observed):
            let effect = try await Controller.withMutations([controller]) { slots in
                let permit = try slots.permit(for: controller)
                let key = try await controller.withdrawalDemand(
                    id,
                    permit: permit,
                    allocationObserved: observed
                )
                if case .retireVM = key { try await controller.retireWithdrawalVM(id, permit: permit) }
                return key
            }
            switch effect {
            case .retireVM: break
            case .release(let claim): work = .release(claim)
            case .reclaim: work = .disk
            }
        case .release(let claim):
            try await claim.deliver(to: controller, withdrawing: id)
            if replacing { return .complete }
            work = .withdrawal(allocationObserved: true)
        case .disk:
            try await DiskResource.withdraw(id, from: controller)
            return .complete
        case .replacement(let demand):
            do {
                try await IndependentLaunch(controller, demand).restoreReplacement(
                    on: controller.launches.resources
                )
            } catch {
                try await Controller.withMutations([controller]) { slots in
                    try controller.journal.checkWithdrawal(id, owner: controller.owner)
                    try await controller.recordReplacementFailure(error, using: slots.permit(for: controller))
                }
                throw error
            }
            return .complete
        }
        return nil
    }
}

extension MemberSettlement: ResourceReconciliation {
    package struct Observation: Sendable, Equatable {
        fileprivate enum Kind: Sendable { case container, allocation, disk }
        fileprivate let transaction: TransactionID
        fileprivate let owner: UUID
        fileprivate let resource: Kind
    }

    package func nextProposal() -> Observation? {
        guard resolved == nil else { return nil }
        let resource: Observation.Kind
        switch work {
        case .inspect, .withdrawal: resource = .container
        case .release: resource = .allocation
        case .disk: resource = .disk
        case .replacement: resource = .container
        }
        return Observation(transaction: transaction, owner: controller.identity, resource: resource)
    }
    package mutating func apply(_ observation: Observation) async throws {
        guard observation == nextProposal() else { throw UnknownDecision(transaction: transaction) }
        resolved = try await reconcile()
    }
    package func resolve() throws -> Controller.Withdrawal {
        guard let resolved else { throw UnknownDecision(transaction: transaction) }
        return resolved
    }
}

/// Adoption and each subsequent repair are distinct observations of the
/// original decision. No caller has to retain a VM slot while awaiting it.
package struct ActivationReview: ResourceReconciliation {
    package enum Proposal: Equatable, Sendable {
        case adopt
        case repair(MemberSettlement.Observation)
        case confirm
    }

    private let controller: Controller
    private let id: TransactionID
    private let committed: Bool
    private var settlement: MemberSettlement?
    private var finished = false

    package init(_ controller: Controller, id: TransactionID, committed: Bool) {
        self.controller = controller
        self.id = id
        self.committed = committed
    }

    package func nextProposal() -> Proposal? {
        guard !finished else { return nil }
        guard let settlement else { return .adopt }
        return settlement.nextProposal().map(Proposal.repair) ?? .confirm
    }

    package mutating func apply(_ key: Proposal) async throws {
        guard nextProposal() == key else { throw UnknownDecision(transaction: id) }
        switch key {
        case .adopt:
            let controller = controller
            let id = id
            let committed = committed
            settlement = try await Controller.withMutations([controller]) { slots in
                try await controller.adoptDecision(
                    id,
                    committed: committed,
                    using: slots.permit(for: controller)
                )
            }
            finished = settlement == nil
        case .repair(let observation):
            try await settlement?.apply(observation)
        case .confirm:
            guard let settlement else { throw UnknownDecision(transaction: id) }
            if let failure = try settlement.resolve().failure { throw Problem(failure) }
            await controller.finishWithdrawalDecision(id)
            finished = true
        }
    }

    package func resolve() throws {
        guard finished else { throw UnknownDecision(transaction: id) }
    }
}
