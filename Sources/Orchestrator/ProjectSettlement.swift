import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

protocol ExclusionOwner: Sendable {
    func releaseExclusion(_ claim: SubnetExclusion?) async
}

extension Daemon: ExclusionOwner {}

struct ProjectReceipt: Sendable {
    let states: [ContainerStatus]
    var prepared = [String]()
    var removed = [String]()
}

/// The project retains its bindings and any removal work independently of
/// operation observers. The observer receives only the resulting receipt.
struct ProjectSettlement: ResourceReconciliation {
    enum Input: Sendable {
        case candidate(ProjectResources, ResourceResult<[ContainerStatus]>)
        case unchanged([ContainerStatus])
    }

    enum Proposal: Equatable, Sendable {
        case releaseBindings(TransactionID)
        case releaseExclusion(UUID)
        case membership(UUID)
        case removeImages(UUID)
    }

    let id: UUID
    let workspace: Workspace
    let change: Workspace.Registration
    let input: Input
    let queue: ResourceQueue
    let images: ProjectImages?
    let removal: ImageCompletion?
    let exclusions: any ExclusionOwner

    private(set) var bindingsReleased = false
    private(set) var exclusionReleased = false
    private(set) var receipt: ProjectReceipt?
    private(set) var pending: RecoveryPending?
    private(set) var imagesConfirmed = false

    func nextProposal() -> Proposal? {
        if !bindingsReleased, case .candidate(let project, _) = input {
            return .releaseBindings(project.transaction)
        }
        if !exclusionReleased, images != nil { return .releaseExclusion(id) }
        if receipt == nil { return .membership(id) }
        if !imagesConfirmed, removal != nil { return .removeImages(id) }
        return nil
    }

    func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        guard case .releaseBindings = proposal, case .candidate(_, let receipt) = input else { return [] }
        return await queue.pending([receipt])
    }

    mutating func apply(_ proposal: Proposal) async throws {
        guard nextProposal() == proposal else { throw Problem("Stale project settlement") }
        switch proposal {
        case .releaseBindings:
            guard case .candidate(let project, _) = input else { throw Problem("Missing candidate") }
            project.releaseBindings()
            bindingsReleased = true
        case .releaseExclusion:
            await exclusions.releaseExclusion(images?.exclusion)
            exclusionReleased = true
        case .membership:
            let outcome: Swift.Result<[ContainerStatus], Error>
            switch input {
            case .unchanged(let states): outcome = .success(states)
            case .candidate(_, let result):
                guard let observed = await result.observation() else { return }
                outcome = observed
            }
            let prepared = await images?.messages ?? []
            do {
                let states = try await workspace.reflect(outcome, registration: change)
                receipt = ProjectReceipt(states: states, prepared: prepared)
            } catch let cleanup as RecoveryPending where cleanup.allRetired && removal != nil {
                receipt = ProjectReceipt(states: cleanup.statuses)
                pending = cleanup
            } catch {
                if !(error is RecoveryPending), !prepared.isEmpty {
                    throw PreparedLaunchFailure(cause: error, images: prepared)
                }
                throw error
            }
        case .removeImages:
            guard let removal, var result = receipt else { throw Problem("Missing image removal owner") }
            do {
                result.removed = try await removal.remove(for: id)
                receipt = result
                imagesConfirmed = true
            } catch {
                let services = result.states.map(\.service).joined(separator: ", ")
                let prefix = result.states.isEmpty ? "" : "Removed containers (\(services)). "
                throw Problem("\(prefix)Image cleanup failed: \(error). Retry the same down command.")
            }
        }
    }

    func resolve() throws -> ProjectReceipt {
        if let pending { throw pending }
        guard let receipt, nextProposal() == nil else { throw Problem("Project settlement pending") }
        return receipt
    }
}

extension ProjectResources {
    func enqueue(
        images: ProjectImages? = nil,
        cancellation: CancellationFence,
        notice: ResourceNotice? = nil
    ) async throws -> ResourceResult<[ContainerStatus]> {
        guard let anchor = targets.first else { throw Problem("Missing project participants") }
        return try await anchor.controller.launches.resources.submit(
            CandidateReconciliation(self, images: images),
            as: .project(transaction),
            cancellation: cancellation,
            notice: notice
        )
    }

    func result() async throws -> [ContainerStatus] {
        let fence = CancellationFence()
        defer { releaseBindings() }
        return try await withTaskCancellationHandler {
            let observation = try await enqueue(cancellation: fence)
            return try await observation.value()
        } onCancel: {
            fence.revoke()
        }
    }

    func releaseBindings() {
        if request.needsNetwork { targets[0].controller.launches.declarations.resolved(transaction) }
        publication.endPreparation()
    }

    func holdDecision() async throws {
        try await Controller.withMutations(targets.map(\.controller)) { slots in
            let work = try targets.map { try $0.bind(slots) }
            let started = work.filter { intent.members[$0.change.owner.service]?.demand.starts == true }
            await publication.holdUndecided(work, started: started)
        }
    }

    func results(
        _ status: CandidateStatus,
        pending: RecoveryPending?
    ) async throws -> [ContainerStatus] {
        var results = ServiceResults()
        let failures = status.failures
        for item in targets {
            let name = item.change.owner.service
            if let missing = status.members[name]?.waitingDependencies {
                results.deferRestart(name, reason: "Waiting for " + missing.joined(separator: ", "))
            } else if let failure = failures[name] {
                if peers == nil && targets.count == 1 {
                    throw Problem("Restart incomplete: \(name): \(failure)")
                }
                results.record(Problem(failure), for: name)
            } else if let pending, gates[item.change.owner]?.isPublished != true {
                results.record(pending, for: name)
            } else {
                results.succeeded.append(await item.controller.status)
            }
        }
        return try results.result()
    }


}
