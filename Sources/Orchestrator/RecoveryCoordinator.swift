import CaseKinds
import Domain
import Foundation
@_spi(RecoveryAdmission) @_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

/// One pass only. A prerequisite must either settle or identify new work.
/// Retry budgets belong to the node that requested the pass.
struct RecoveryCoordinator {
    enum Node: String, CaseIterable {
        case session, handoff, exclusiveAccess, builder
    }

    enum Progress {
        case settled
        case waiting(Node)
        case blocked(Error)
    }

    private var prerequisites: PrerequisitePath<Node>

    init(_ target: Node) { prerequisites = PrerequisitePath(target) }
    var next: Node? { prerequisites.next }
    func settled(_ node: Node) -> Bool { prerequisites.completed.contains(node) }

    mutating func record(_ progress: Progress, for node: Node) throws {
        guard next == node else { throw Problem("Stale recovery result: \(node)") }
        switch progress {
        case .settled: prerequisites.settle()
        case .waiting(let prerequisite): try prerequisites.require(prerequisite)
        case .blocked(let error): throw error
        }
    }
}


struct PrerequisitePath<Node: Hashable> {
    private var path: [Node]
    private(set) var completed = Set<Node>()

    init(_ root: Node) { path = [root] }
    var next: Node? { path.last }

    mutating func settle() {
        if let node = path.popLast() { completed.insert(node) }
    }

    mutating func require(_ node: Node) throws {
        guard !path.contains(node) else {
            let cycle = (path + [node]).map { String(describing: $0) }.joined(separator: " -> ")
            throw Problem("Recovery cycle: \(cycle)")
        }
        guard !completed.contains(node) else {
            throw Problem("Recovery made no progress: \(node) was already settled")
        }
        path.append(node)
    }
}


extension Daemon {
    @CaseKind
    enum Reconciliation: Sendable {
        case networkChanged
        case project(String)

        func target(needsNetworkReset: Bool) -> (scope: RecoveryScope, selected: String) {
            switch self {
            case .networkChanged: (.home, "")
            case .project(let name): (needsNetworkReset ? .home : .projects([name]), name)
            }
        }
    }

    func recoveryClaims(_ requested: RecoveryScope) async -> RecoveryScope {
        guard case .projects(let names, _, _) = requested else { return requested }
        var ports = Set<String>()
        for name in names {
            guard let workspace = workspaces[name] else { continue }
            let resource = await workspace.resource(for: [], action: .start)
            ports.formUnion(resource.ports)
        }
        return .projects(names, ports: ports)
    }

    func prepareRetrySession(_ operation: OperationScope) async throws {
        guard await networkNeedsRepair() else { return }
        try await requestObservations(.networkChanged, command: nil, operation: operation)
    }

    func prepareNetworkForRetry() async -> Bool {
        guard !closing, !Task.isCancelled else { return false }
        if await networkNeedsRepair() {
            let result = await reconcile(.networkChanged, for: .session)
            guard result.code == 0 else { return false }
        }
        return !closing && !needsNetworkReset && recovery?.kind != .home
    }

    func networkNeedsRepair() async -> Bool {
        if needsNetworkReset { return true }
        do {
            let snapshot = try await networkObserver.readOnlySnapshot()
            return !networkAdmission.accepts(snapshot)
        } catch { return true }
    }

    private enum Prerequisite {
        case none, network, project
    }

    private func prerequisite(for request: any CommandInput) async throws -> Prerequisite {
        let project = request.project
        guard !project.isEmpty, !isBusy(.project(project)) else { return .none }

        if let restriction = isolation[project] {
            // Only operations that can already run in the partition may skip repair.
            do { try restriction.check(request, store: store) } catch { return .project }
        }

        let files = try store.files(project: project, service: "recovery")
        for operation in try files.outstandingOperations() {
            if request.targets.isEmpty || !operation.permits(request.targets) { return .project }
        }

        var requiresNetwork = try request.requiresNetwork(in: files)
        guard let workspace = workspaces[project] else { return requiresNetwork ? .network : .none }
        let affected = await workspace.targets(Array(request.targets))
        if try files.pendingAbort() != nil || files.pendingRelease() != nil {
            if request.command.mutation == .up || request.command.mutation == .down { return .project }
            for member in affected where await member.needsNetworkAdmission { return .project }
        }

        for member in affected {
            if await member.needsNetworkObservation { return .project }
            if case .dispatched = try await member.pendingRestart() { return .project }
            if await member.hasPendingRelease { requiresNetwork = true }
            if await member.needsNetworkAdmission { requiresNetwork = true }
        }
        return requiresNetwork ? .network : .none
    }


    @CaseKind
    enum RecoveryPurpose {
        case restore
        case session
        case command(CommandPreparation)
    }

    private func survey(_ request: any CommandInput) async throws -> (Reconciliation, RecoveryPurpose)? {
        if request.needsImageNetwork {
            return await networkNeedsRepair() ? (.networkChanged, .session) : nil
        }
        guard let action = request.command.mutation, action != .stop else { return nil }
        let requirement = try await prerequisite(for: request)
        guard requirement != .none else { return nil }

        let repair = await networkNeedsRepair()
        guard repair || requirement == .project else { return nil }
        if repair, requirement == .network, isolation[request.project]?.permitted != nil {
            return (.networkChanged, .session)
        }
        let event: Reconciliation = repair ? .networkChanged : .project(request.project)
        return (event, .command(CommandPreparation(request, action: action)))
    }


    func requestPrerequisites(
        _ request: any CommandInput,
        operation: OperationScope
    ) async throws {
        if request.command.mutation == .up || request.needsImageNetwork,
            let pending = try store.pendingShutdown(), pending.requiresVacantHome
        {
            try await withPreparation(in: .home, operation: operation) { permit in
                try await self.settleVacantHome(pending, using: permit)
            }
            return
        }

        guard let (event, purpose) = try await survey(request) else { return }
        switch purpose {
        case .command(let command):
            try await requestObservations(event, command: command, operation: operation)
        case .session:
            try await requestObservations(event, command: nil, operation: operation)
        case .restore: throw Problem("Command cannot initiate restoration")
        }
    }

    /// Admission can request a session and a review of existing owners. It
    /// cannot initiate a full restore or create a policy launch.
    private func requestObservations(
        _ event: Reconciliation,
        command: CommandPreparation?,
        operation: OperationScope
    ) async throws {
        guard serving else { throw Problem("Daemon not serving: \(lifecycle)") }
        if let command, command.action == .start || command.action == .restart,
            let pending = try store.pendingShutdown(), !pending.permitsAutomaticRecovery,
            startupAuthority == nil
        {
            let membership = try store.membership(project: command.project)
            guard let membership, pending.permitsExplicitCommand(in: command.project, current: membership.id),
                command.targets.allSatisfy({ membership[$0].id != nil })
            else { throw Problem("Unverified service in shutdown recovery") }
        }
        let requested = event.target(needsNetworkReset: needsNetworkReset).scope
        try await withPreparation(in: requested, operation: operation) { permission in
            let snapshot = try await self.observeNetwork(permission: .preparation(permission))
            if let command {
                try await self.requestProjectInventory(command, permission: permission, observed: snapshot)
            }
        }
    }

    private func withPreparation(
        in requested: RecoveryScope,
        operation: OperationScope,
        observe: @escaping @Sendable (PreparationPermit) async throws -> Void
    ) async throws {
        let scope = await recoveryClaims(requested)
        try await enter([], action: nil, cancellable: true, operation: operation, repair: scope)
        defer { finishRecovery() }
        try Task.checkCancellation()
        let permission = try operation.prepare(in: store, clock: clock)
        try await launches.run { try await observe(permission) }
        try permission.recheck(in: store, clock: clock)
        guard !closing else { throw CancellationError() }
    }


    func reconcile(_ event: Reconciliation, budget: RestorationBudget) async -> Output {
        await reconcile(event, for: .restore, budget: budget)
    }

    private func reconcile(
        _ event: Reconciliation,
        for purpose: RecoveryPurpose,
        budget: RestorationBudget = .automatic
    ) async -> Output {
        do {
            return try await runRecovery(event, for: purpose, budget: budget)
        } catch {
            return Output(code: 1, stderr: "Reconciliation: \(error)\n")
        }
    }

    private func runRecovery(
        _ event: Reconciliation,
        for purpose: RecoveryPurpose,
        budget: RestorationBudget
    ) async throws -> Output {
        guard serving else { throw Problem("Daemon not serving: \(lifecycle)") }
        let (requested, selected) = event.target(needsNetworkReset: needsNetworkReset)
        let scope = await recoveryClaims(requested)
        guard serving, admission.beginRecovery(scope) else { throw Problem("Busy. Retry the operation.") }
        let recoveryID = admission.recoveryID
        defer { if admission.recoveryID == recoveryID { finishRecovery() } }

        try Task.checkCancellation()
        let result = try await launches.run {
            switch purpose {
            case .restore:
                return try await self.reconcileResources(
                    selected,
                    budget: budget
                )
            case .session:
                _ = try await self.observeNetwork()
            case .command: throw Problem("Command preparation requires admission")
            }
            return Output(code: 0)
        }
        guard !closing else { throw CancellationError() }
        return result
    }
}


/// A projection of the current inventory, not a replacement for live controllers.
/// Timers can narrow the eligible set. Only an explicit repair may widen it.
struct LiveInventory {
    let files: [any ManagedStorage]
    let partition: (any RestrictedInventory)?

    func plan(in workspace: Workspace) async throws -> ResourceInventory {
        try await workspace.planRestoration(files, validating: partition.map { Set($0.permitted.keys) })
    }
}


extension Daemon {
    func liveInventory(in name: String, repairing: Bool) async throws -> LiveInventory {
        var excluded = Set<String>()
        if let restriction = isolation[name] {
            guard case .services(let prior) = restriction else { throw restriction.issue }
            guard let current = try store.membership(project: name), current.id == prior.projectID,
                prior.permitted.allSatisfy({ current[$0.key].id == $0.value })
            else { throw Problem("Project membership changed during isolation") }
            excluded = prior.blocked
            if repairing {
                let project = workspace(name)
                var inUse = Set<String>()
                var unverified = Set<String>()
                for member in await project.targets(Array(prior.blocked)) where await member.hasGuest {
                    inUse.insert(member.owner.service)
                    do { try await member.verifyStorage() } catch { unverified.insert(member.owner.service) }
                }
                let stopped = prior.blocked.subtracting(inUse)
                excluded = try store.repair(project: name, services: stopped).union(unverified)
            }
        }

        if let partition = try store.partition(project: name, excluding: excluded) {
            return LiveInventory(files: partition.available, partition: partition)
        }

        guard excluded.isEmpty else { throw Problem("Unverified service recovery for \(name)") }
        let files = try store.existing(project: name)
        if repairing {
            try store.requireIndexedStorage(project: name)
            for file in files { _ = try file.load() }
            _ = try store.projectReport(name).reservations(validating: nil)
        }
        return LiveInventory(files: files, partition: nil)
    }
}
