import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// The durable decision selects the inventory. A failed delivery only
/// requests withdrawal. It never supplies the authority to undo a launch.
struct CandidateReconciliation: ResourceReconciliation {
    enum Proposal: Sendable {
        case resources([ResourceKey])
        case observations
        case images(TransactionID)
        case decision(TransactionID)
        case outcome(TransactionID)
    }

    private enum Inventory: Sendable {
        case observing
        case images(CandidateSnapshot)
        case open(CandidateInventory)
        case withdrawal(ResourceResult<[String]>)
        case retirement(ResourceResult<[ContainerStatus]>)
        case publication(ResourceResult<Void>, CandidateSnapshot)
        case stoppingForeground(StopReceipts, RecoveryPending)
        case settled([ContainerStatus])
    }

    private var project: ProjectResources
    private let images: ProjectImages?
    private var inventory = Inventory.observing
    private var diagnostic: (any Error)?
    private var queue: ResourceQueue { project.targets[0].controller.launches.resources }

    init(_ project: ProjectResources, images: ProjectImages? = nil) {
        self.project = project
        self.images = images
    }

    var cancellable: Bool {
        if case .open = inventory { return true }
        if case .images = inventory { return true }
        return false
    }

    func nextProposal() async throws -> Proposal? {
        switch inventory {
        case .observing: return .decision(project.transaction)
        case .images: return .images(project.transaction)
        case .open(let active):
            // Even after cancellation or withdrawal, account for every
            // dispatched effect before selecting the next inventory.
            if active.pending != nil { return .observations }
            do {
                if let keys = try await active.schedulableKeys() { return .resources(keys) }
                return .decision(project.transaction)
            } catch is CancellationError {
                return .decision(project.transaction)
            } catch {
                try await project.holdDecision()
                throw error as? UnknownDecision ?? UnknownDecision(transaction: project.transaction)
            }
        case .withdrawal, .retirement, .publication, .stoppingForeground:
            return .outcome(project.transaction)
        case .settled: return nil
        }
    }

    func waiting(for proposal: Proposal) async throws -> [ResourceQueue.Version] {
        if case .outcome = proposal {
            switch inventory {
            case .withdrawal(let result): return await queue.pending([result])
            case .retirement(let result): return await queue.pending([result])
            case .publication(let result, _): return await queue.pending([result])
            case .stoppingForeground(let stops, _): return await queue.pending(stops.receipts)
            default: throw Problem("No outstanding decision")
            }
        }
        if case .observations = proposal, case .open(let active) = inventory {
            return await active.waitingForOwners()
        }
        guard let links = project.peers, case .resources(let keys) = proposal,
            case .container(let id, let key) = keys.first, id == project.transaction
        else { return [] }
        do {
            let snapshot = try project.snapshot()
            guard snapshot.decision == .open, let member = snapshot.status.members[key.name],
                member.target == key, !member.needsSettlement
            else { return [] }
            return try await links.waiting(for: key, status: member)
        } catch {
            try await project.holdDecision()
            throw UnknownDecision(transaction: id, diagnostic: String(describing: error))
        }
    }

    mutating func apply(_ proposal: Proposal) async throws {
        switch (inventory, proposal) {
        case (_, .decision(let id)) where id == project.transaction:
            do {
                let current = try project.snapshot()
                if case .open = inventory, current.decision == .open, Task.isCancelled {
                    try project.beginWithdrawal()
                    diagnostic = CancellationError()
                    inventory = .observing
                    return
                }
                inventory = try await owners(for: current)
            } catch {
                try await project.holdDecision()
                throw UnknownDecision(transaction: id)
            }

        case (.images(let snapshot), .images(let id)) where id == project.transaction:
            do {
                guard let images else { throw Problem("Missing image preparation owner") }
                project = try await images.resolve(project, against: snapshot)
                inventory = .observing
            } catch {
                try await withdraw(error)
            }

        case (.open(var active), .resources(let keys)):
            do {
                let cancellation = try await active.queue.childCancellation(of: .project(project.transaction))
                try await active.enqueue(keys, cancellation: cancellation)
                inventory = .open(active)
            } catch {
                try await withdraw(error)
            }

        case (.open(var active), .observations):
            do {
                try await active.collect()
                inventory = .open(active)
            } catch {
                try await withdraw(error)
            }

        case (.withdrawal(let child), .outcome(project.transaction)):
            guard let receipt = await child.observation() else { return }
            switch receipt {
            case .success(let failures): throw rejection(failures)
            case .failure(let error): throw rejection([String(describing: error)])
            }
        case (.retirement(let child), .outcome(project.transaction)):
            guard let receipt = await child.observation() else { return }
            inventory = .settled(try receipt.get())
        case (.publication(let child, let current), .outcome(project.transaction)):
            guard let receipt = await child.observation() else { return }
            var outstanding: RecoveryPending?
            if case .failure(let error) = receipt {
                let interrupted = await pending(error)
                if let failure = error as? UnpublishedCommit,
                    let stops = try await stopUnattachedForeground(failure, pending: interrupted)
                {
                    inventory = .stoppingForeground(stops, interrupted)
                    return
                }
                if current.status.failures.isEmpty { throw interrupted }
                outstanding = interrupted
            }
            let states = try await project.results(current.status, pending: outstanding)
            inventory = .settled(states)

        case (.stoppingForeground(let stops, let interrupted), .outcome(project.transaction)):
            guard let result = await stops.read() else { return }
            if case .failure(let error) = result {
                throw RecoveryPending(
                    transaction: project.transaction,
                    cause: Problem("\(interrupted). \(error)")
                )
            }
            throw interrupted

        default: throw Problem("Resource notification belongs to another decision")
        }
    }

    /// Only a live foreground request can lose its attachment here.
    /// Inherited targets belong to the regular decision review.
    private func stopUnattachedForeground(
        _ issue: UnpublishedCommit,
        pending: RecoveryPending
    ) async throws -> StopReceipts? {
        guard project.intent.foreground,
            let request = project.targets.first?.command?.submission,
            request.foregroundSession != nil
        else { return nil }
        let confirmation = issue.confirmation
        guard request.id == project.intent.operation, confirmation.id == project.transaction else {
            throw pending
        }
        do {
            let targets = try confirmation.foregroundTargets(in: project.request.project)
            let stop = try await StopReconciliation.admitForeground(
                confirmation,
                targets: targets,
                among: project.targets.map(\.controller)
            )
            return try await stop.enqueue(on: queue)
        } catch {
            throw RecoveryPending(transaction: project.transaction, cause: Problem("\(pending). \(error)"))
        }
    }

    private mutating func withdraw(_ error: Error) async throws {
        diagnostic = error
        do {
            try project.beginWithdrawal(failure: String(describing: error))
            inventory = .observing
        } catch {
            try await project.holdDecision()
            throw UnknownDecision(transaction: project.transaction)
        }
    }

    private func owners(for current: CandidateSnapshot) async throws -> Inventory {
        let key = ResourceQueue.Key.decision(current.request.id)
        switch current.decision {
        case .open:
            if current.intent.needsImages { return .images(current) }
            return .open(try CandidateInventory(project))
        case .withdrawing:
            let cleanup = project.withdrawal(current, on: queue)
            return .withdrawal(try await queue.submit(cleanup, as: key))
        case .committed where current.intent.action == .down:
            let removal = try RemovalReconciliation(
                current.request,
                storage: project.storage,
                network: project.networks,
                work: project.targets
            )
            return .retirement(try await queue.submit(removal, as: key))
        case .committed:
            let participants = project.targets.filter {
                current.status.members[$0.change.owner.service]?.resident == true
            }
            let published = PublicationResources(
                request: current.request,
                members: participants.map(\.controller),
                storage: project.storage,
                networks: project.networks,
                queue: queue
            )
            return .publication(try await queue.submit(published, as: key), current)
        }
    }

    private func pending(_ cause: any Error) async -> RecoveryPending {
        try? await project.holdDecision()
        return cause as? RecoveryPending ?? RecoveryPending(transaction: project.transaction, cause: cause)
    }

    private func rejection(_ errors: [String]) -> any Error {
        let cause = diagnostic ?? CancellationError()
        guard !errors.isEmpty else { return cause }
        return Problem("\(cause). Cleanup incomplete: \(errors.joined(separator: ", "))")
    }

    func resolve() throws -> [ContainerStatus] {
        guard case .settled(let results) = inventory else {
            throw UnknownDecision(transaction: project.transaction)
        }
        return results
    }
}
