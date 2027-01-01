import Domain
import Foundation
import NetworkAPI

/// Opening a withdrawal changes the decision. A transaction ID alone
/// identifies an observation, never the writer that may revoke it.
package struct WithdrawalPermit: ~Copyable, Sendable {
    private enum Source: Sendable {
        case assignment(UUID)
        case participant(Owner)
        case abandoned(ProjectID)
    }

    package let transaction: TransactionID
    private let source: Source

    fileprivate init(_ id: TransactionID, assignment: UUID) {
        transaction = id
        source = .assignment(assignment)
    }

    init(_ id: TransactionID, participant: Owner) {
        transaction = id
        source = .participant(participant)
    }

    package func check(project: String, identity: ProjectID, intent: ProjectIntent?) throws {
        switch source {
        case .assignment(let id):
            guard intent?.deliveryOwner == id else { throw UnknownDecision(transaction: transaction) }
        case .participant(let owner):
            guard owner.project == project, intent == nil || intent?.members[owner.service] != nil
            else { throw UnknownDecision(transaction: transaction) }
        case .abandoned(let expected):
            guard identity == expected, intent != nil else { throw UnknownDecision(transaction: transaction) }
        }
    }
}

extension WithdrawalPermit {
    fileprivate init(abandoned id: TransactionID, project: ProjectID) {
        transaction = id
        source = .abandoned(project)
    }
}

@_spi(DaemonHost) extension ProjectJournal {
    package func withdrawAbandoned(_ id: TransactionID, project: ProjectID) throws {
        try beginWithdrawal(WithdrawalPermit(abandoned: id, project: project), failure: nil)
    }
}

extension CandidateAssignment {
    package func withdraw(
        _ transaction: TransactionID,
        in journal: any ProjectJournal,
        failure: String?
    ) throws {
        try journal.beginWithdrawal(WithdrawalPermit(transaction, assignment: id), failure: failure)
    }
}


/// Each participant advances independently. Only abort needs evidence
/// from the complete set, including owners retaining durable cleanup.
package struct WithdrawalSettlement: Sendable {
    package let transaction: TransactionID
    package let candidate: CandidateSnapshot?

    fileprivate init(_ candidate: CandidateSnapshot) {
        self.candidate = candidate
        transaction = candidate.request.id
    }

    init(untracked transaction: TransactionID) {
        self.transaction = transaction
        candidate = nil
    }
}


package struct CandidateWithdrawal: ResourceReconciliation {
    package enum Proposal: Equatable {
        case register, collect, abort
    }

    let work: [Participant]
    private let assignment: CandidateAssignment
    let decision: CandidateSnapshot
    let storage: any ProjectJournal
    let networks: any NetworkService
    let queue: ResourceQueue

    private(set) var receipts: [ResourceResult<Controller.Withdrawal>]?
    private(set) var outcomes: [Controller.Withdrawal]?
    private(set) var aborted = false

    package init(
        work: [Participant],
        assignment: CandidateAssignment,
        decision: CandidateSnapshot,
        storage: any ProjectJournal,
        networks: any NetworkService,
        queue: ResourceQueue
    ) {
        self.work = work
        self.assignment = assignment
        self.decision = decision
        self.storage = storage
        self.networks = networks
        self.queue = queue
    }

    package func nextProposal() -> Proposal? {
        guard receipts != nil else { return .register }
        guard let outcomes else { return .collect }
        for case .unresolved in outcomes { return nil }
        return aborted ? nil : .abort
    }

    package func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        guard proposal == .collect, let receipts else { return [] }
        return await queue.pending(receipts)
    }

    package mutating func apply(_ proposal: Proposal) async throws {
        guard nextProposal() == proposal else { throw Problem("Stale withdrawal") }
        let request = decision.request
        switch proposal {
        case .register:
            let names = work.map(\.change.owner.service)
            guard decision.decision == .withdrawing, storage.project == request.project,
                assignment.id == decision.intent.deliveryOwner,
                Set(names) == Set(decision.intent.members.keys), work.allSatisfy(assignment.includes),
                try storage.isWithdrawing(decision),
                names.count == decision.status.members.count, Set(names) == Set(decision.status.members.keys),
                work.allSatisfy({ $0.change.owner.project == request.project })
            else { throw Problem("Withdrawal participants changed") }
            let entries = work.map {
                (
                    ResourceQueue.Key.settlement(request.id, $0.controller.identity),
                    WithdrawalMember(item: $0, decision: decision)
                )
            }
            receipts = try await queue.submitGroup(entries, cancellation: CancellationFence(), notice: nil)

        case .collect:
            guard let receipts else { throw Problem("Missing withdrawal owners") }
            var observed = [Controller.Withdrawal]()
            for receipt in receipts {
                guard let result = await receipt.observation() else { return }
                observed.append(try result.get())
            }
            outcomes = observed

        case .abort:
            do {
                try await Reconciler.cancel(
                    WithdrawalSettlement(decision),
                    storage: storage,
                    networks: networks
                )
            } catch {
                throw Problem((failures + ["abort: \(error)"]).joined(separator: ", "))
            }
            aborted = true
        }
    }

    private var failures: [String] { (outcomes ?? []).compactMap(\.failure).sorted() }

    package func resolve() throws -> [String] {
        guard nextProposal() == nil else { throw Problem("Incomplete withdrawal") }
        return failures
    }
}


struct WithdrawalMember: ResourceReconciliation {
    let item: Participant
    let decision: CandidateSnapshot
    private(set) var repair: MemberSettlement?
    private(set) var outcome: Controller.Withdrawal?

    private var name: String { item.change.owner.service }

    func nextProposal() async -> ResourceKey? {
        guard outcome == nil else { return nil }
        if let key = repair?.nextKey { return key }
        let request = decision.request
        guard let status = decision.status.members[name] else { return .project(request.id) }
        if status.replaced { return .container(request.id, status.target) }
        if await item.controller.activationStatus(request.id) != .absent {
            return .container(request.id, status.target)
        }
        if request.needsNetwork, decision.intent.members[name]?.demand == .create {
            return .disk(request.id, status.target)
        }
        return nil
    }

    mutating func apply(_ key: ResourceKey) async throws {
        let id = decision.request.id
        guard decision.decision == .withdrawing,
            let status = decision.status.members[name], key.participant == status.target
        else { throw Problem("Withdrawal owner missing") }
        guard await nextProposal() == key else { return }
        if case .disk = key, repair == nil {
            do {
                try await item.borrow { work in
                    try await DiskResource.discardStage(status.target, transaction: id, work: work)
                }
                outcome = .complete
            } catch {
                outcome = .unresolved("Disk withdrawal: \(error)")
            }
            return
        }

        do {
            var current = try repair ?? MemberSettlement(item.controller, in: decision)
            outcome = try await current.deliver(key)
            repair = current
        } catch {
            if repair == nil && !status.replaced {
                outcome = .unresolved("\(name): rollback ownership: \(error)")
            } else {
                outcome = .retained("\(name): \(error)")
            }
        }
    }

    func resolve() async throws -> Controller.Withdrawal {
        guard await nextProposal() == nil else { throw Problem("Incomplete member withdrawal") }
        return outcome ?? .complete
    }
}
