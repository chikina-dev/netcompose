import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// A scan binds names to the identities it actually inspected. Delivery
/// rechecks the binding even if the same controller object is still alive.
struct InventoryRegistry: Sendable {
    struct Observation: Sendable {
        let outcome: ResourceInventory.Result
        let ready: [Owner: RestorationAttempt]
    }

    private var members = [ContainerID: Controller]()
    private var targets = [Owner: ContainerID]()
    private let projects: [ResourceInventory]

    private enum Key: Hashable {
        case project(String)
        case network(ProjectID)
        case container(ContainerID)
    }

    /// A collision invalidates both claimants, including the first one.
    /// Unrelated declarations can still participate in the address plan.
    static func conflicts(in plans: [ResourceInventory]) async throws -> [String: Problem] {
        var observed = [Key: String]()
        var issues = [String: Problem]()
        for plan in plans {
            try Task.checkCancellation()
            let name = plan.definition.name
            var keys = plan.identities.values.map(Key.container)
            keys.append(.project(name))
            if let network = plan.network { keys.append(.network(network.declaration.id)) }
            for key in keys {
                if let prior = observed.updateValue(name, forKey: key) {
                    let issue = Problem("Duplicate inventory identity for \(prior) and \(name): \(key)")
                    issues[prior] = issue
                    issues[name] = issue
                }
            }
            do {
                let registry = try Self([plan])
                for member in plan.ordered { _ = try await registry.current(registry.id(member)) }
            } catch let issue as Problem {
                issues[name] = issue
            }
        }
        return issues
    }

    init(_ projects: [ResourceInventory]) throws {
        self.projects = projects
        var names = Set<String>()
        var generations = Set<ProjectID>()
        for plan in projects {
            let name = plan.definition.name
            guard names.insert(name).inserted, plan.identities.count == plan.ordered.count,
                Set(plan.definition.services.keys) == Set(plan.identities.keys)
            else { throw Problem("Incomplete or duplicate project: \(name)") }
            if let network = plan.network {
                guard network.project == name, generations.insert(network.declaration.id).inserted else {
                    throw Problem("Conflicting network declaration: \(name)")
                }
            }
            for member in plan.ordered {
                let owner = member.owner
                guard owner.project == name, let id = plan.identities[owner.service],
                    members.updateValue(member, forKey: id) == nil,
                    targets.updateValue(id, forKey: owner) == nil
                else { throw Problem("Conflicting container identity for \(owner.service)") }
            }
        }
    }

    func id(_ member: Controller) throws -> ContainerID {
        guard let id = targets[member.owner], members[id] === member else {
            throw Problem("Unregistered owner: \(member.owner.service)")
        }
        return id
    }

    func current(_ id: ContainerID) async throws -> Controller {
        guard let member = members[id], await member.containerID == id else {
            throw Problem("Stale inventory key: \(id)")
        }
        return member
    }

    /// Project roots are independent. Each accepted candidate runs on the
    /// ordinary queue. Only the observer joins their results.
    func reconcile(
        _ observed: Observation,
        notifying notices: AsyncStream<Notice>.Continuation? = nil
    ) async throws -> ResourceInventory.Result {
        guard observed.ready.allSatisfy({ targets[$0.key] == $0.value.target }) else {
            throw Problem("Allocation receipt belongs to a different container")
        }
        var result = observed.outcome
        let reports = try await withThrowingTaskGroup(of: [Notice].self) { group in
            for project in projects {
                let demands = project.ordered.compactMap { observed.ready[$0.owner] }
                guard !demands.isEmpty else { continue }
                group.addTask { try await review(project, demands: demands, notifying: notices) }
            }
            var notices = [Notice]()
            for try await batch in group { notices += batch }
            return notices
        }
        for notice in reports.sorted(by: { $0.owner.project < $1.owner.project }) {
            if let wait = notice.wait {
                result.wait(notice.owner, attempt: wait.attempt, for: wait.missing)
            }
            if let failure = notice.failure { result.report(notice.owner, failure) }
        }
        return result
    }

    struct Notice: Sendable {
        let owner: Owner
        var wait: ResourceInventory.Result.DependencyWait?
        var failure: (any Error)?
    }

    private func review(
        _ project: ResourceInventory,
        demands: [RestorationAttempt],
        notifying notices: AsyncStream<Notice>.Continuation?
    ) async throws -> [Notice] {
        let peers = Dictionary(uniqueKeysWithValues: project.ordered.map { ($0.owner, $0) })
        let sources = Dictionary(uniqueKeysWithValues: peers.map { ($0.key.service, $0.value.availability) })
        guard let queue = project.ordered.first?.launches.resources else {
            throw Problem("Missing launch queue")
        }
        let keys = Dictionary(
            uniqueKeysWithValues: demands.map {
                ($0.target, ResourceQueue.Key.restoration($0.target, $0.diagnosticID))
            }
        )

        // The project order is topological. Reject cycles and missing owners
        // before any delivery can wait for a peer that cannot run.
        var remaining = Set(keys.keys)
        let entries = try demands.map { attempt -> (ResourceQueue.Key, RestorationOwner) in
            guard remaining.remove(attempt.target) != nil,
                attempt.runningPrerequisites.isDisjoint(with: remaining),
                !attempt.runningPrerequisites.contains(attempt.target),
                let member = members[attempt.target], let key = keys[attempt.target],
                peers[member.owner] === member, member.launches.resources === queue
            else { throw Problem("Invalid restoration order or owner") }
            let delivery = RestorationOwner(
                member: member,
                attempt: attempt,
                key: key,
                prerequisites: attempt.runningPrerequisites.compactMap { keys[$0] },
                interrupted: project.stops?.targets[member.owner.service],
                sources: sources,
                notice: Notice(owner: member.owner)
            )
            return (key, delivery)
        }

        let cancellation = CancellationFence()
        let results = try await queue.submitGroup(entries, cancellation: cancellation, notice: nil)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Notice.self) { group in
                for result in results { group.addTask { try await result.value() } }
                var reports = [Notice]()
                for try await report in group {
                    notices?.yield(report)
                    reports.append(report)
                }
                return reports
            }
        } onCancel: {
            cancellation.revoke()
        }
    }
}


/// The inventory can only submit a declaration for the original attempt.
/// It rereads the child's result after a wakeup, including failed returns.
private struct RestorationOwner: ResourceReconciliation {
    enum Proposal: Sendable { case inspect, observe }
    enum Delivery: Sendable {
        case launch(ProjectResources, ResourceResult<[ContainerStatus]>)
        case allocation(ResourceResult<Void>)
        case finished
    }

    let member: Controller
    let attempt: RestorationAttempt
    let key: ResourceQueue.Key
    let prerequisites: [ResourceQueue.Key]
    let interrupted: ContainerID?
    let sources: [String: DependencySource]
    var notice: InventoryRegistry.Notice
    var delivery: Delivery?

    private var queue: ResourceQueue { member.launches.resources }

    func nextProposal() -> Proposal? {
        switch delivery {
        case nil: .inspect
        case .launch, .allocation: .observe
        case .finished: nil
        }
    }

    func waiting(for proposal: Proposal) async -> [ResourceQueue.Version] {
        switch delivery {
        case .launch(_, let receipt): return await queue.pending([receipt])
        case .allocation(let receipt): return await queue.pending([receipt])
        case .finished: return []
        case nil:
            var waiting = [ResourceQueue.Version]()
            for source in prerequisites {
                if let version = await queue.version(of: source) { waiting.append(version) }
            }
            return waiting
        }
    }

    mutating func apply(_ proposal: Proposal) async throws {
        do {
            switch (proposal, delivery) {
            case (.inspect, nil):
                try Task.checkCancellation()
                try await register()
            case (.observe, .launch(let candidate, let receipt)):
                guard let result = await receipt.observation() else { return }
                candidate.releaseBindings()
                await member.releaseRestoration(attempt)
                delivery = .finished
                _ = try result.get()
            case (.observe, .allocation(let receipt)):
                guard let result = await receipt.observation() else { return }
                delivery = .finished
                try result.get()
            default: throw Problem("Stale restoration observation")
            }
        } catch {
            notice.failure = error
            delivery = .finished
        }
    }

    private mutating func register() async throws {
        guard await member.containerID == attempt.target else { throw Problem("Stale restoration owner") }
        let missing = attempt.missingDependencies(in: member.owner.project) {
            sources[$0]?.available(in: nil)
        }
        let cancellation = try await queue.childCancellation(of: key)
        if !missing.isEmpty {
            notice.wait = .init(owner: member.owner, attempt: attempt, missing: missing)
            let allocation = DeferredAllocation(member: member, attempt: attempt)
            delivery = .allocation(
                try await queue.submit(
                    allocation,
                    as: .deferredAllocation(attempt.target, attempt.diagnosticID),
                    cancellation: cancellation
                )
            )
            return
        }

        guard
            let candidate = try await ProjectResources.admitRestoration(
                member,
                attempt: attempt,
                interrupted: interrupted.map { [$0] } ?? [],
                sources: sources
            )
        else {
            delivery = .finished
            return
        }
        do {
            let receipt = try await candidate.enqueue(cancellation: cancellation)
            delivery = .launch(candidate, receipt)
        } catch {
            candidate.releaseBindings()
            await member.releaseRestoration(attempt)
            throw error
        }
    }

    func resolve() throws -> InventoryRegistry.Notice {
        guard case .finished = delivery else { throw Problem("Incomplete inventory delivery") }
        return notice
    }
}
