import CaseKinds
import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

/// Retain accepted target identities independently of the lifetime of the
/// waiter. Only the final per-member result can discharge a shutdown target.
struct ExplicitReview {
    private var awaiting = Set<UUID>()
    private var completed = Set<ContainerID>()
    private var retiring = [UUID: ProjectID]()
    private var retired = Set<ProjectID>()

    mutating func register(_ request: OperationRequest) {
        awaiting.insert(request.id)
        if request.action == .down, request.targets.isEmpty {
            retiring[request.id] = request.incarnation
        }
    }

    mutating func observe(in store: any OperationReader) throws {
        for id in awaiting {
            guard let progress = try store.progress(id) else { continue }
            completed.formUnion(progress.achieved)
            guard let code = progress.terminalCode else { continue }
            awaiting.remove(id)
            if let owner = retiring.removeValue(forKey: id), code == 0 { retired.insert(owner) }
        }
    }

    var isEmpty: Bool { awaiting.isEmpty && completed.isEmpty && retired.isEmpty }
    func hasReceipt(for handoff: ShutdownTarget) -> Bool {
        if !completed.isEmpty { return true }
        return handoff.retired?.contains { name, id in
            retired.contains(id) && handoff.retiredOwner(of: name) == id
        } == true
    }
    func covers(_ handoff: ShutdownTarget, in store: any ProjectLookup) throws -> Bool {
        guard !handoff.projects.isEmpty, hasReceipt(for: handoff) else { return false }
        for name in handoff.outstanding {
            guard let membership = try store.membership(project: name),
                handoff.identities?[name] == membership.id
            else { return false }
            for service in membership.services.keys {
                guard let disk = membership[service].id, completed.contains(disk) else { return false }
            }
        }
        return true
    }
}

struct StartupReview {
    let handoff: ShutdownTarget
    let instance: InstanceID
    let session: Generation
    let projects: Set<String>
    private(set) var verificationDue = false

    mutating func requestVerification() { verificationDue = true }
    mutating func beginVerification() { verificationDue = false }
}


/// Observation alone cannot authorize a mutation. Retain the operation across
/// a lost handoff reply, but never replay it against a replacement instance.
@CaseKind
enum NetworkAdmission {
    case ready(NetworkEpoch)
    case pending(SessionHandoff?)

    var requiresHandoff: Bool { kind == .pending }

    func accepts(_ snapshot: NetworkSnapshot) -> Bool {
        guard case .ready(let epoch) = self else { return false }
        return epoch == NetworkEpoch(snapshot)
    }

    mutating func invalidate() {
        if case .ready = self { self = .pending(nil) }
    }

    mutating func request(for observed: NetworkSnapshot) -> SessionHandoff {
        if case .pending(let request?) = self, request.instance == observed.instance,
            request.previous == observed.session || observed.handoff == request
        {
            return request
        }
        let request = SessionHandoff(instance: observed.instance, previous: observed.session)
        self = .pending(request)
        return request
    }
}


/// Reading the handoff authorizes no effects. The management session and
/// all restoration batches in this daemon share one durable reservation.
enum StartupRecovery {
    case observed(ShutdownTarget)
    case reserved(ShutdownTarget)
}


struct StartupInventory: Sendable {
    let classified: ResourceInventory.Classified
    var pool: [ResourceInventory]
    let deferred: StartupProjects
    let ports: Set<String>?
    let images: [ImageUse]
    let snapshot: NetworkSnapshot?
    let pending: ShutdownTarget?
    let projects: Set<String>

    var hasPool: Bool { !pool.isEmpty || !deferred.isEmpty }

    /// nil means that the busy ports could not be enumerated. Portless
    /// owners remain independent even in that case.
    static func reservedPorts(in projects: StartupProjects) throws -> Set<String> {
        var ports = Set<String>()
        for entry in projects.values {
            for file in try entry.get() {
                guard let record = try file.load() else { continue }
                ports.formUnion(record.boot.spec.ports.map(\.endpoint))
            }
        }
        return ports
    }

    func including(_ plans: [ResourceInventory]) -> Self {
        var complete = self
        complete.pool += plans
        return complete
    }
}

extension Daemon {
    /// A retired declaration belongs to the network journal. If that is
    /// the only remaining owner, a failed delivery cannot quarantine the
    /// project name. Both startup and per-project classification use this rule.
    private func classifyFailure(_ error: Problem, in project: String, discovery: DiscoveredProject) {
        if case .success(let files) = discovery, files.isEmpty {
            do {
                let journal = try store.files(project: project, service: "recovery")
                if try journal.pendingRelease()?.owner != nil,
                    try journal.projectIdentity() == nil, try store.membership(project: project) == nil,
                    try journal.outstandingOperations().isEmpty, try journal.pendingAbort() == nil
                {
                    try store.requireIndexedStorage(project: project)
                    if let entry = try store.pendingShutdown(), entry.outstanding.contains(project) {
                        throw Problem("Retirement does not match the shutdown owner")
                    }
                    return
                }
            } catch {
                isolation[project] = .shared(Problem("Cannot verify retirement: \(error)"))
                return
            }
        }
        isolation[project] = .shared(error)
    }

    func classifyProjects(_ projects: StartupProjects) async throws -> StartupInventory? {
        await resumeRetirements()
        let snapshot: NetworkSnapshot?
        let pending: ShutdownTarget?
        do { (snapshot, pending) = try await startupNetwork() } catch {
            networkAdmission = .pending(nil)
            for (project, discovery) in projects {
                classifyFailure(Problem("Shutdown recovery: \(error)"), in: project, discovery: discovery)
            }
            return nil
        }
        let remote = Set(snapshot?.transactions.values.map { $0 } ?? [])
        // A stale attachment or unfinished decision may need a remote
        // round trip. Register that scope before doing any of its work.
        var discovery = projects
        for name in remote where discovery[name] == nil { discovery[name] = .success([]) }
        let cleanup = try store.networkCleanup()
        var delayed = remote.union(cleanup.declarations.keys)
        for name in try store.unfinishedProjects() where !delayed.contains(name) {
            let journal = try store.files(project: name, service: "recovery")
            do {
                if try journal.pendingAbort() != nil
                    || journal.outstandingOperations().contains(where: { $0.change.needsNetwork })
                {
                    delayed.insert(name)
                }
            } catch {
                // Reopen classifies the damaged owner without sharing its wait.
                delayed.insert(name)
            }
        }
        let deferred = discovery.filter { delayed.contains($0.key) }
        let ports = try? StartupInventory.reservedPorts(in: deferred)
        let plans = try await openInventory(
            discovery.filter { !delayed.contains($0.key) },
            in: snapshot,
            attachments: .allocation
        )
        let images = plans.flatMap(\.images)
        if deferred.isEmpty, isolated.isEmpty { try await catalog.adoptLegacyTags(images) }
        // A local-only project has no share of the address pool. Establish
        // disjointness before allowing it to run alongside the pool owner.
        let independent = try await InventoryRegistry.conflicts(in: plans).isEmpty
        var pool = [ResourceInventory]()
        var local = [ResourceInventory]()
        for plan in plans {
            if plan.definition.services.values.contains(where: { service in
                service.ports.contains { ports?.contains($0.endpoint) != false }
            }) {
                pool.append(plan)
                continue
            }
            guard independent, plan.network != nil, plan.issue == nil else {
                local.append(plan)
                continue
            }
            let shared = plan.poolParticipants
            let isolated = Set(plan.identities.keys).subtracting(shared)
            if !isolated.isEmpty { local.append(plan.selecting(isolated, needsNetwork: false)) }
            pool.append(plan.selecting(shared, needsNetwork: true))
        }
        let classified = try await ResourceInventory.classify(
            local,
            networks: runtime.networkService,
            mode: .startup,
            networkReady: snapshot != nil,
            observed: snapshot,
            startup: recoveredSession
        )
        return StartupInventory(
            classified: classified,
            pool: pool,
            deferred: deferred,
            ports: ports,
            images: images,
            snapshot: snapshot,
            pending: pending,
            projects: Set(projects.keys)
        )
    }

    enum AttachmentOwner { case projectDecision, allocation }

    private func openInventory(
        _ projects: StartupProjects,
        in snapshot: NetworkSnapshot?,
        attachments: AttachmentOwner = .projectDecision
    ) async throws -> [ResourceInventory] {
        var plans = [ResourceInventory]()

        for name in projects.keys.sorted() {
            try Task.checkCancellation()
            do {
                let plan = try await reopen(
                    name,
                    discovery: projects[name] ?? .success([]),
                    inspection: snapshot.map(NetworkInspection.init(proposed:)),
                    budget: .automatic,
                    attachments: attachments
                )
                plans.append(plan)
            } catch {
                try Task.checkCancellation()
                let problem = Problem("Cannot recover project \(name): \(error)")
                classifyFailure(problem, in: name, discovery: projects[name] ?? .failure(problem))
                if let file = try? store.files(project: name, service: "recovery") {
                    if let abort = try? file.pendingAbort() { scheduleConfirmation(abort, project: name) }
                    if let release = try? file.pendingRelease() {
                        scheduleConfirmation(release.id, project: name)
                    }
                    for operation in (try? file.outstandingOperations()) ?? []
                    where operation.change.needsNetwork {
                        scheduleConfirmation(operation.change.id, project: name)
                    }
                }
                FileHandle.standardError.write(Data("\(problem)\n".utf8))
            }
        }
        return plans
    }

    func acceptInventory(_ inventory: ResourceInventory.Classified) async throws -> Admission.Grant {
        for (owner, attempt) in inventory.observation.ready {
            let member = try await inventory.registry.current(attempt.target)
            guard owner == member.owner else { throw Problem("Changed restoration owner") }
        }
        let grant = try admission.handOffInventory(inventory.observation.ready)
        receiveRestoration(inventory.observation.outcome)
        return grant
    }

    /// Once the owners have been registered, observation of their results
    /// cannot exclude unrelated commands or hold a successor recovery.
    func restoreInventory(_ inventory: ResourceInventory.Classified) async throws -> ResourceInventory.Result
    {
        let grant = try await acceptInventory(inventory)
        // With no dispatchable owner the current snapshot still belongs to
        // the scan. Finish verifying it before waking due policy launches.
        guard !inventory.observation.ready.isEmpty else { return inventory.observation.outcome }
        finishRecovery()
        return try await settleOwners(inventory, grant: grant)
    }

    /// Only classification requires home exclusion. A delayed launch retains
    /// its own claim while other owners publish and admit new commands.
    func settleStartup(_ batch: StartupInventory, grant: Admission.Grant) async throws {
        async let local = settleOwners(batch.classified, grant: grant)
        let (inventory, network) = try await settleStartupPool(batch)
        try await finishStartup(inventory, failures: local.failures + network.failures)
    }

    private func settleStartupPool(
        _ initial: StartupInventory
    ) async throws -> (StartupInventory, ResourceInventory.Result) {
        guard initial.hasPool else { return (initial, ResourceInventory.Result()) }
        let scope = admission.recoveryID
        defer { if admission.recoveryID == scope { finishRecovery() } }
        let pending = try await launches.run {
            try await self.openInventory(initial.deferred, in: initial.snapshot)
        }
        if !initial.deferred.isEmpty, isolated.isEmpty {
            try await catalog.adoptLegacyTags(initial.images + pending.flatMap(\.images))
        }
        let batch = initial.including(pending)
        let inventory = try await launches.run {
            try await ResourceInventory.classify(
                batch.pool,
                networks: self.runtime.networkService,
                mode: .startup,
                networkReady: batch.snapshot != nil,
                observed: batch.snapshot,
                startup: self.recoveredSession
            )
        }
        try Task.checkCancellation()
        let grant = try await acceptInventory(inventory)
        finishRecovery()
        let outcome = try await settleOwners(inventory, grant: grant)
        return (batch, outcome)
    }

    /// A shared network observation does not imply a shared VM lifetime.
    /// Each notice corresponds to the original attempt and retires one grant.
    func settleOwners(
        _ classified: ResourceInventory.Classified,
        grant: Admission.Grant,
        retrying: Bool = false
    ) async throws -> ResourceInventory.Result {
        var remaining = classified.observation.ready
        defer { relinquish(grant) }
        if classified.mode.automatic && !remaining.isEmpty {
            try Task.checkCancellation()
            try reserveStartupRecovery()
        }
        let updates = AsyncStream<InventoryRegistry.Notice>.makeStream()
        return try await withThrowingTaskGroup(of: ResourceInventory.Result.self) { group in
            group.addTask {
                defer { updates.continuation.finish() }
                return try await classified.settle(notifying: updates.continuation)
            }
            for await notice in updates.stream {
                guard let attempt = remaining.removeValue(forKey: notice.owner) else {
                    throw Problem("Unknown restoration participant")
                }
                var outcome = ResourceInventory.Result()
                if let wait = notice.wait {
                    guard wait.owner == notice.owner, wait.attempt == attempt else {
                        throw Problem("Stale restoration wait")
                    }
                    outcome.wait(wait.owner, attempt: attempt, for: wait.missing)
                }
                receiveRestoration(outcome, submitted: retrying ? [notice.owner: attempt] : nil)
                relinquish(grant, owners: [notice.owner])
                await refreshDependencies()
                notifyRestoredDependents(of: notice.owner, target: attempt.target)
            }
            try Task.checkCancellation()
            guard let result = try await group.next(), remaining.isEmpty else {
                throw Problem("Missing restoration participant")
            }
            return result
        }
    }

    private func finishStartup(_ batch: StartupInventory, failures: [String]) async throws {
        let snapshot = batch.snapshot
        if let pending = batch.pending, let snapshot {
            startupReview = StartupReview(
                handoff: pending,
                instance: snapshot.instance,
                session: snapshot.session,
                projects: batch.projects
            )
            do {
                let plan = try RecoveryPlan(selected: "", local: batch.projects, network: snapshot)
                let applied = plan.applied(failures: failures)
                _ = try await verifyRecovery(
                    applied,
                    in: inspectForCompletion(),
                    handoff: pending,
                    session: snapshot.session
                )
            } catch {
                FileHandle.standardError.write(Data("Shutdown recovery pending: \(error)\n".utf8))
            }
        }
        if let snapshot {
            let storage = try store.files(project: "network", service: "receipts")
            await NetworkCoordinator.deliverNotices(
                for: snapshot.instance,
                storage: storage,
                networks: runtime.networkService
            )
        }
    }

    /// Rechecking a lost read is safe. Never repeat the launch or spend an
    /// automatic recovery slot to obtain evidence.
    private func inspectForCompletion() async throws -> NetworkSnapshot {
        do { return try await runtime.networkService.inspect() } catch {
            try Task.checkCancellation()
            guard !closing else { throw CancellationError() }
            return try await runtime.networkService.inspect()
        }
    }

    func verifyPendingStartup(_ review: StartupReview) async {
        guard admission.beginRecovery(.home) else { return }
        defer { finishRecovery() }
        do {
            try await verifyStoppedProjects(review)
            try await completeStartupReview(review)
        } catch {
            FileHandle.standardError.write(Data("Shutdown verification pending: \(error)\n".utf8))
        }
    }


    /// A cold stop can prove absence without opening the whole project.
    /// Once every target has a receipt, use the normal inventory checks
    /// under the home claim before releasing any remaining isolation.
    private func verifyStoppedProjects(_ review: StartupReview) async throws {
        let target = review.handoff
        guard !target.permitsAutomaticRecovery, startupAuthority == nil,
            try explicitReview.covers(target, in: store)
        else { return }
        for name in target.outstanding where isolation[name] != nil {
            guard case .shared = isolation[name] else { continue }
            let members = await workspaces[name]?.targets([]) ?? []
            for member in members where await member.hasGuest {
                throw Problem("Live member still owns the isolated project")
            }
            let state = try await inspectForCompletion()
            guard state.instance == review.instance, state.session == review.session,
                try store.pendingShutdown() == target, try explicitReview.covers(target, in: store)
            else { throw Problem("Shutdown owners changed") }
            _ = try await reconcileProject(
                name,
                inspection: NetworkInspection(proposed: state),
                intent: .prepareCommand(superseding: []),
                budget: .automatic
            )
        }
    }

    /// Hold the home claim until the old owner's evidence is complete.
    /// A scan or another command may already have finished it while we waited.
    func settleVacantHome(_ expected: ShutdownTarget, using permission: PreparationPermit) async throws {
        guard let current = try store.pendingShutdown() else { return }
        guard current == expected, current.requiresVacantHome, recovery?.kind == .home else {
            throw Problem("Shutdown handoff changed. Retry up.")
        }
        let observed = try await observeNetwork(permission: .preparation(permission), verifying: current)
        try permission.recheck(in: store, clock: clock)
        let review = StartupReview(
            handoff: startupAuthority ?? current,
            instance: observed.instance,
            session: observed.session,
            projects: []
        )
        try await completeStartupReview(review)
    }

    private func completeStartupReview(_ review: StartupReview) async throws {
        let final = try await inspectForCompletion()
        guard review.instance == final.instance, review.session == final.session else {
            throw Problem("Network changed during startup recovery")
        }
        let local = try Set(store.projects()).union(review.projects)
        let plan = try RecoveryPlan(selected: "", local: local, network: final)
        for name in plan.targets {
            let anchor = try store.files(project: name, service: "recovery")
            _ = try anchor.reservations(validating: nil)
            guard let workspace = workspaces[name] else { continue }
            for member in await workspace.targets([]) {
                guard await !member.needsNetworkObservation else {
                    throw Problem("Network observation pending: \(member.owner.service)")
                }
                if let id = await member.containerID {
                    let file = try store.files(
                        project: name,
                        service: member.owner.service
                    )
                    if try file.allocationRecoveryExhausted(id) {
                        throw Problem(
                            "Network restoration still blocked for \(name)/\(member.owner.service)"
                        )
                    }
                }
            }
        }
        let applied = plan.applied(failures: [])
        _ = try await verifyRecovery(applied, in: final, handoff: review.handoff, session: review.session)
    }


    private func acquireSession(
        on networks: any NetworkService,
        observing current: NetworkSnapshot
    ) async throws -> NetworkSnapshot {
        let request = networkAdmission.request(for: current)
        let ranges = try sessionReservations()
        let ready = try await networks.establish(NetworkSession(request, subnets: ranges))
        recoveredSession = ready
        networkAdmission = .ready(NetworkEpoch(ready.snapshot))
        await builder?.resumeNetwork()
        return ready.snapshot
    }


    /// An automatic review of an inherited candidate cannot acquire a
    /// new cold-start grant after shutdown recovery was refused.
    func requireAutomaticRecovery() throws {
        guard let pending = try store.pendingShutdown() else { return }
        if let admitted = startupAuthority {
            guard try store.includingRetirements(since: admitted) == pending else {
                throw Problem("Shutdown recovery owner changed")
            }
        } else if !pending.permitsAutomaticRecovery {
            throw Problem("Automatic recovery exhausted. Retry the affected operation.")
        }
    }

    @discardableResult
    private func reserveStartupRecovery() throws -> ShutdownTarget? {
        let current = try store.pendingShutdown()
        switch startupRecovery {
        case .none:
            guard current == nil else { throw Problem("Unobserved shutdown handoff") }
            return nil
        case .reserved(let issued):
            let latest = try store.includingRetirements(since: issued)
            guard latest == current else { throw Problem("Shutdown recovery owner changed") }
            return latest
        case .observed(let original):
            let expected = try store.includingRetirements(since: original)
            guard expected == current, expected.permitsAutomaticRecovery else {
                throw Problem("Automatic recovery exhausted. Retry the affected operation.")
            }
            let issued = try store.beginShutdownRecovery(for: expected)
            startupRecovery = issued.map(StartupRecovery.reserved)
            return issued
        }
    }

    private func startupNetwork() async throws -> (NetworkSnapshot?, ShutdownTarget?) {
        let networks = runtime.networkService
        networkAdmission = .pending(nil)
        try Task.checkCancellation()
        let handoff = try store.pendingShutdown()
        startupRecovery = handoff.map(StartupRecovery.observed)
        if handoff?.permitsAutomaticRecovery == false {
            throw Problem("Automatic recovery exhausted. Retry the affected operation.")
        }

        let observed: NetworkSnapshot
        do { observed = try await networks.inspect() } catch {
            FileHandle.standardError.write(Data("Network observation pending: \(error)\n".utf8))
            return (nil, nil)
        }

        try Task.checkCancellation()
        let pending = try reserveStartupRecovery()
        do {
            try await builder?.suspendNetwork()
            let state = try await acquireSession(on: networks, observing: observed)
            return (state, pending)
        } catch {
            FileHandle.standardError.write(Data("Network recovery pending: \(error)\n".utf8))
            return (nil, pending)
        }
    }

    private func planPartition(
        _ partition: any RestrictedInventory,
        in project: Workspace
    ) async throws -> ResourceInventory {
        let plan = try await project.planRestoration(
            partition.available,
            validating: Set(partition.permitted.keys)
        )
        if let issue = plan.issue { throw issue }
        isolation[project.project] = .services(partition)
        return plan
    }


    /// Only a new management session or a quarantined project without any
    /// admitted guests can recover directly from disk.
    func reopen(
        _ name: String,
        discovery: DiscoveredProject,
        inspection: NetworkInspection?,
        budget: RestorationBudget,
        attachments: AttachmentOwner = .projectDecision,
        purpose: Controller.ReconciliationIntent = .resume
    ) async throws -> ResourceInventory {
        let snapshot = inspection?.snapshot
        if budget.isAutomatic, case .resume = purpose { try requireAutomaticRecovery() }
        let files: [any ManagedStorage]
        let blocked: Set<String>
        switch discovery {
        case .success(let discovered):
            files = discovered
            blocked = []
        case .failure(RestrictedProject.isolated(let partition)):
            guard snapshot?.transactions.values.contains(name) != true else {
                throw Problem("Network transaction requires a full inventory")
            }
            if let inspection {
                try await detachRetiredGuests(in: partition.available, inspection: inspection)
            }
            return try await planPartition(partition, in: workspace(name))
        case .failure(RestrictedProject.awaitingDecision(let discovered, let failed)):
            files = discovered.filter { !failed.contains($0.service) }
            blocked = failed
        case .failure(let error):
            throw error
        }

        let anchor = try store.files(project: name, service: "recovery")
        let operations = try anchor.outstandingOperations()
        guard operations.allSatisfy({ blocked.isEmpty || $0.permits(blocked) })
        else { throw Problem("Recovery targets changed during isolation") }
        var observation = inspection
        if let inspection, attachments == .projectDecision || !operations.isEmpty || !blocked.isEmpty {
            observation = try await detachRetiredGuests(in: files, inspection: inspection)
        }

        let project = workspace(name, reloading: true)
        if let inherited = inheritedDecisions[name] { try await project.deferReopen(inherited) }
        try await project.reconcile(
            observation,
            operations: operations,
            intent: purpose,
            budget: budget,
            unavailable: blocked,
            opening: true
        )
        for file in files {
            guard case .blocked(.retiring(let record)) = file.observeStorage() else { continue }
            let transfer = DiskTransfer(file: file, target: record.id)
            guard let key = try await transfer.converge(on: launches.resources, as: .transfer(record.id))
            else { continue }
            do {
                try await reclaimDisk(key)
            } catch {
                scheduleRetirement(key)
                FileHandle.standardError.write(Data("Disk cleanup pending for \(key.id): \(error)\n".utf8))
            }
        }
        let remaining = try store.existing(project: name)
        // A shared decision can be the only reason the initial inventory
        // could not be partitioned. Re-evaluate after that obligation ends.
        if let partition = try store.partition(project: name, excluding: blocked) {
            return try await planPartition(partition, in: project)
        }
        guard blocked.isEmpty else { throw Problem("Service recovery requires verified membership") }
        let plan = try await project.planRestoration(remaining)
        isolation[name] = nil
        return plan
    }


    // Only a cold start under the exclusive home lock proves the previous
    // management process and its VMs have exited. A session change alone cannot.
    @discardableResult
    private func detachRetiredGuests(
        in files: [any ManagedStorage],
        inspection: NetworkInspection
    ) async throws -> NetworkInspection {
        let snapshot = inspection.snapshot
        var detached = Set<Owner>()
        for file in files {
            let owner = Owner(project: file.project, service: file.service)
            guard let binding = snapshot.bindings[owner] else { continue }
            guard let record = try file.inspect().record else {
                throw Problem("Cannot verify previous attachment for \(file.service)")
            }
            // A pending return or transfer owns the detach and its retry
            // budget. The allocation review below will observe it first.
            guard try file.pendingNetworkRelease(record.id) == nil else { continue }
            try await runtime.attachments.reconcile(binding, in: file, epoch: NetworkEpoch(snapshot))
            detached.insert(owner)
        }
        guard !detached.isEmpty else { return inspection }
        let current = try await NetworkInspection(inspecting: runtime.networkService)
        try NetworkEpoch(snapshot).verify(current.snapshot)
        guard detached.isDisjoint(with: current.snapshot.bindings.keys) else {
            throw Problem("Previous network attachment still present")
        }
        return current
    }


    func reconcileBuilder(_ state: NetworkSnapshot) async throws {
        if await builder?.ownsNetwork == true {
            _ = try RecoveryPlanner.builder(state, inUse: true)
            return
        }
        guard let work = BuilderNetwork(state) else { return }
        if let builder {
            try await builder.retireNetwork(work)
        } else {
            try await runtime.networkService.retireBuilder(work)
        }
    }

    /// The caller only needs the current session. Attachment cleanup belongs
    /// to the stop group after it has recorded intent and verified VM absence.
    func requestStopObservation(
        project: String,
        targets: [Controller],
        holding resources: [Resource],
        permit: CommandPermit
    ) async -> NetworkEpoch? {
        for member in targets where await member.needsNetworkObservation {
            let scope: RecoveryScope = needsNetworkReset ? .home : .projects([project])
            guard admission.beginRecovery(scope, holding: resources) else { return nil }
            defer { finishRecovery() }
            do {
                return try await NetworkEpoch(observeNetwork(holding: resources, permission: .stop(permit)))
            } catch {
                FileHandle.standardError.write(Data("Network observation pending: \(error)\n".utf8))
                return nil
            }
        }
        return nil
    }

    func requestProjectInventory(
        _ command: CommandPreparation,
        permission: PreparationPermit,
        observed snapshot: NetworkSnapshot
    ) async throws {
        try permission.require(command)
        let key = ResourceQueue.Key.projectInventory(command.project, permission.projectID)
        let owner = ProjectInventoryReview(
            daemon: self,
            command: command,
            permission: permission,
            snapshot: snapshot,
            key: key
        )
        try await owner.converge(on: launches.resources, as: key)
        try permission.recheck(in: store, clock: clock)
    }

    fileprivate func inventoryForReview(
        _ command: CommandPreparation,
        snapshot: NetworkSnapshot,
        permission: PreparationPermit
    ) async throws -> [Controller] {
        try permission.require(command)
        try permission.recheck(in: store, clock: clock)
        guard networkAdmission.accepts(snapshot) else { throw Problem("Network session changed") }
        // Only a scoped client operation can retry the local import beyond
        // its automatic budget. Network repair and scans use discovery alone.
        if case .shared = isolation[command.project] {
            try store.requireIndexedStorage(project: command.project)
            try permission.recheck(in: store, clock: clock)
            try store.resumeMigration(project: command.project)
            // The command was selected before these service IDs existed.
            // A fresh selection must authorize work on the imported project.
            if permission.projectID == nil, try store.membership(project: command.project) != nil {
                throw Problem(
                    "Imported \(command.project). Run the command again to select the imported services."
                )
            }
        }
        return try await prepareMembers(command, snapshot: snapshot)
    }

    /// A full retirement can use the last verified inventory without
    /// reconstructing launch permissions for a damaged declaration.
    private func prepareMembers(
        _ command: CommandPreparation,
        snapshot: NetworkSnapshot
    ) async throws -> [Controller] {
        let name = command.project
        let project = workspace(name)
        // A survey has no command head. Only adopting a committed successor
        // may cancel the previous exit's deadline.
        let intent = Controller.ReconciliationIntent.prepareCommand(superseding: [])
        let anchor = try store.files(project: name, service: "recovery")

        if command.action == .down, command.targets.isEmpty, isolation[name] == nil {
            try await project.reconcile(
                NetworkInspection(proposed: snapshot),
                operations: anchor.outstandingOperations(),
                intent: intent,
                budget: .automatic
            )
            return await project.targets([])
        }

        let plan = try await reconcileProject(
            name,
            inspection: NetworkInspection(proposed: snapshot),
            intent: intent,
            budget: .automatic
        )
        return plan.ordered
    }


    func reconcileResources(_ selected: String, budget: RestorationBudget) async throws -> Output {
        let cleanup = await resumeRetirements(
            project: selected.isEmpty ? nil : selected
        )
        if selected.isEmpty {
            try refreshDiskIsolation()
        }
        let pending = selected.isEmpty ? try store.pendingShutdown() : nil
        let local: Set<String>
        if selected.isEmpty {
            let unfinished = try store.unfinishedProjects()
            local = try Set(store.projects())
                .union(workspaces.keys).union(unfinished).union(isolated.keys)
                .union(pending?.outstanding ?? [])
        } else {
            local = [selected]
        }

        let networks = runtime.networkService
        let inspection = try await inspectNetwork(
            permission: budget.isAutomatic ? nil : .restoration(budget, project: selected),
            verifying: pending
        )
        let snapshot = inspection.snapshot
        try Task.checkCancellation()
        let recoveryPlan = try RecoveryPlan(selected: selected, local: local, network: snapshot)
        let targets = recoveryPlan.targets

        var plans = [ResourceInventory]()
        var failures = cleanup
        if !budget.isAutomatic {
            for disk in try store.retirements() where selected.isEmpty || disk.project == selected {
                failures.append(disk.description)
            }
        }

        for name in targets {
            try Task.checkCancellation()
            do {
                if name.hasPrefix("@disk/"), let issue = isolated[name] { throw issue }
                let plan = try await reconcileProject(name, inspection: inspection, budget: budget)
                plans.append(plan)
            } catch { failures.append("\(name): \(error)") }
        }

        let classified = try await ResourceInventory.classify(
            plans,
            networks: networks,
            mode: .reconcile(budget),
            observed: snapshot
        )
        for name in targets { await discardExpiredRetries(in: name) }
        let result = try await restoreInventory(classified)
        failures += result.failures

        try Task.checkCancellation()
        let applied = recoveryPlan.applied(failures: failures)
        return try await verifyRecovery(
            applied,
            in: networks.inspect(),
            handoff: pending == nil ? nil : startupAuthority ?? pending,
            session: snapshot.session
        )
    }

    func observeNetwork(
        holding resources: [Resource] = [],
        permission: NetworkObservationPermit? = nil,
        verifying handoff: ShutdownTarget? = nil
    ) async throws -> NetworkSnapshot {
        try await inspectNetwork(holding: resources, permission: permission, verifying: handoff).snapshot
    }

    func inspectNetwork(
        holding resources: [Resource] = [],
        permission: NetworkObservationPermit? = nil,
        verifying handoff: ShutdownTarget? = nil
    ) async throws -> NetworkInspection {
        let review = SessionReview(
            daemon: self,
            holding: resources,
            permission: permission,
            verification: handoff
        )
        let inspection = try await review.converge(on: launches.resources, as: .networkSession)
        try permission?.check(at: clock.now)
        guard networkAdmission.accepts(inspection.snapshot) else { throw Problem("Network session changed") }
        return inspection
    }

    /// Inspection can proceed without a recovery slot. Session mutation
    /// needs an issued attempt, an explicit command or a verified handoff.
    private func authorizeSession(
        permission: NetworkObservationPermit?,
        verification: ShutdownTarget?
    ) throws {
        try permission?.check(at: clock.now)
        let pending = try store.pendingShutdown()
        if let verification, verification != pending { throw Problem("Shutdown handoff changed") }
        if let pending, !pending.permitsAutomaticRecovery, startupAuthority == nil {
            if permission != nil { return }
            if verification != nil, try permitsShutdownVerification(pending) { return }
            throw Problem("Automatic recovery exhausted. Retry the affected operation.")
        }
        try reserveStartupRecovery()
    }

    fileprivate func reviewSession(
        holding resources: [Resource],
        permission: NetworkObservationPermit?,
        verification: ShutdownTarget?
    ) async throws -> NetworkInspection {
        let vacancy = verification.flatMap(VacantShutdown.init)
        try permission?.check(at: clock.now)
        let networks = runtime.networkService
        let observed: NetworkInspection?
        do {
            observed = try await NetworkInspection(inspecting: networks)
        } catch {
            guard recovery?.kind == .home else {
                throw Problem("Network service changed. Retry after network reconnection.")
            }
            observed = vacancy == nil ? nil : try await NetworkInspection(proposed: networks.reconnect())
        }
        let notices: Set<PendingAcknowledgement>
        if let vacancy, let observed {
            notices = try await finalNotices(for: vacancy, in: observed.snapshot)
        } else {
            notices = []
        }

        var coordinator = RecoveryCoordinator(.session)
        var inspection = observed
        while let node = coordinator.next {
            try permission?.check(at: clock.now)
            try Task.checkCancellation()
            guard !closing else { throw CancellationError() }
            let progress: RecoveryCoordinator.Progress
            do {
                switch node {
                case .session:
                    if let inspection, networkAdmission.accepts(inspection.snapshot) {
                        let verify = recovery?.kind == .home && !coordinator.settled(.handoff)
                        progress = verify && !coordinator.settled(.builder) ? .waiting(.builder) : .settled
                    } else {
                        progress = .waiting(.handoff)
                    }
                case .builder:
                    guard let inspection else { throw Problem("Missing network observation") }
                    try authorizeSession(permission: permission, verification: verification)
                    try await reconcileBuilder(inspection.snapshot)
                    progress = .settled
                case .exclusiveAccess:
                    try admission.requireExclusiveAccess(holding: resources)
                    try await RecoveryPlanner.checkNetworkReset(connectedGuests: hasConnectedGuests())
                    try permission?.check(at: clock.now)
                    progress = .settled
                case .handoff:
                    if coordinator.settled(.exclusiveAccess) {
                        networkAdmission.invalidate()
                        let current: NetworkSnapshot
                        if let observed {
                            current = observed.snapshot
                        } else {
                            current = try await networks.reconnect()
                        }
                        try authorizeSession(permission: permission, verification: verification)
                        try await builder?.suspendNetwork()
                        try permission?.check(at: clock.now)
                        let connected = try await acquireSession(on: networks, observing: current)
                        try refreshStartupReview(in: connected)
                        inspection = NetworkInspection(proposed: connected)
                        progress = .settled
                    } else {
                        progress = .waiting(.exclusiveAccess)
                    }
                }
            } catch {
                progress = .blocked(error)
            }
            try coordinator.record(progress, for: node)
        }
        guard let inspection, networkAdmission.accepts(inspection.snapshot) else {
            throw Problem("Session unavailable")
        }
        if let verification, !notices.isEmpty {
            let target = startupAuthority ?? verification
            guard target.revision == verification.revision, let vacancy = VacantShutdown(target),
                try await finalNotices(for: vacancy, in: inspection.snapshot) == notices
            else { throw Problem("Shutdown acknowledgement owners changed") }
            try await deliverFinalNotices(notices, in: inspection.snapshot, permission: permission)
        }
        return inspection
    }

    private func deliverFinalNotices(
        _ notices: Set<PendingAcknowledgement>,
        in snapshot: NetworkSnapshot,
        permission: NetworkObservationPermit?
    ) async throws {
        let journal = try store.files(project: "network", service: "receipts")
        for notice in notices {
            try permission?.check(at: clock.now)
            guard !closing, !Task.isCancelled else { throw CancellationError() }
            guard try journal.hasPendingAcknowledgement(notice) else { continue }
            await NetworkCoordinator.notify(
                notice,
                for: snapshot.instance,
                storage: journal,
                networks: runtime.networkService
            )
        }
    }

    /// A replacement network service needs the saved exclusions before
    /// assigning any dynamic subnet. This grants no authority to start peers.
    private func sessionReservations() throws -> [String: Set<String>] {
        var ranges = [String: Set<String>]()
        for project in try store.projects() {
            ranges[project] = try store.protectedSubnets(project: project)
        }
        return ranges
    }

    /// Explicit work reopens only the requested generation. It never gives
    /// startup policy permission to dispatch another member of the home.
    func reviewAcceptedTargets(_ request: OperationRequest? = nil) {
        guard startupAuthority == nil else { return }
        if let request { explicitReview.register(request) }
        guard !explicitReview.isEmpty else { return }
        do {
            guard let marker = try store.pendingShutdown(), !marker.permitsAutomaticRecovery else {
                explicitReview = ExplicitReview()
                return
            }
            try explicitReview.observe(in: store)
            let latest = try store.includingRetirements(since: marker)
            guard try explicitReview.covers(latest, in: store), let ready = recoveredSession else { return }
            startupReview = StartupReview(
                handoff: latest,
                instance: ready.snapshot.instance,
                session: ready.snapshot.session,
                projects: try Set(store.projects())
            )
            startupReview?.requestVerification()
        } catch {
            FileHandle.standardError.write(Data("Unverified shutdown targets: \(error)\n".utf8))
        }
    }

    /// A completed command can prove its own targets even if it needed
    /// no network session. This permits verification, never a policy boot.
    func permitsShutdownVerification(_ pending: ShutdownTarget) throws -> Bool {
        if let issued = startupAuthority ?? startupReview?.handoff {
            return try store.includingRetirements(since: issued) == pending
        }
        guard pending.revision != nil, pending.attempt > 0 else { return false }
        if let vacancy = VacantShutdown(pending) { return vacancy.finalNotices(in: store) != nil }
        if pending.outstanding.isEmpty { return true }
        return try explicitReview.covers(pending, in: store)
    }

    func refreshStartupReview(in snapshot: NetworkSnapshot) throws {
        let projects = try Set(store.projects())
        guard var pending = try store.pendingShutdown() else { return }
        if startupAuthority == nil, pending.permitsAutomaticRecovery {
            guard let issued = try reserveStartupRecovery() else { return }
            pending = issued
        }
        guard try permitsShutdownVerification(pending) else { return }
        startupReview = StartupReview(
            handoff: pending,
            instance: snapshot.instance,
            session: snapshot.session,
            projects: projects
        )
    }

    private func finalNotices(
        for vacancy: VacantShutdown,
        in snapshot: NetworkSnapshot
    ) async throws -> Set<PendingAcknowledgement> {
        guard await builder?.ownsNetwork != true else {
            throw Problem("Unresolved network ownership during shutdown verification")
        }
        for workspace in workspaces.values {
            for member in await workspace.targets([]) {
                guard await member.containerID == nil, await !member.hasGuest,
                    await member.obligations.isEmpty
                else { throw Problem("Unresolved shutdown owner: \(member.owner.service)") }
            }
        }
        guard !closing, isolation.isEmpty, confirmations.isEmpty, exclusions.isEmpty,
            hostRetries.entries.isEmpty, let notices = vacancy.finalNotices(in: store),
            vacancy.accepts(snapshot, accountingFor: notices)
        else { throw Problem("Shutdown inventory changed") }
        return notices
    }

    private func hasConnectedGuests() async -> Bool {
        for project in workspaces.values {
            for member in await project.targets([]) where await member.hasNetworkGuest { return true }
        }
        return false
    }

    func reconcileProject(
        _ name: String,
        inspection: NetworkInspection,
        intent: Controller.ReconciliationIntent = .resume,
        budget: RestorationBudget
    ) async throws -> ResourceInventory {
        let snapshot = inspection.snapshot
        let previousControllers = await workspaces[name]?.targets([]) ?? []
        let plan: ResourceInventory
        if case .services(let previous) = isolation[name] {
            let project = workspace(name)
            let anchor = try store.files(project: name, service: "recovery")
            guard try anchor.pendingAbort() == nil, try anchor.pendingRelease() == nil,
                !snapshot.transactions.values.contains(name)
            else { throw Problem("Network transaction requires a full inventory") }

            let scope = try await liveInventory(in: name, repairing: true)
            let operations = try anchor.outstandingOperations()
            try scope.partition?.validate(operations)

            // Only owners absent from this live workspace can have a cold NIC.
            let registered = Set(await project.targets([]).map(\.owner.service))
            let recovered = scope.files.filter {
                previous.blocked.contains($0.service) && !registered.contains($0.service)
            }
            let current = try await detachRetiredGuests(in: recovered, inspection: inspection)
            try await project.reconcile(
                current,
                operations: operations,
                intent: intent,
                within: scope.partition,
                budget: budget
            )
            plan = try await scope.plan(in: project)
            if let issue = plan.issue { throw issue }
            isolation[name] = scope.partition.map(ProjectIsolation.services)
        } else if isolated[name] != nil {
            let discovery = DiscoveredProject { try store.discover(project: name) }
            try store.requireIndexedStorage(project: name)
            plan = try await reopen(
                name,
                discovery: discovery,
                inspection: inspection,
                budget: budget,
                purpose: intent
            )
        } else {
            let project = workspace(name)
            let file = try store.files(project: name, service: "recovery")
            try await project.reconcile(
                inspection,
                operations: file.outstandingOperations(),
                intent: intent,
                budget: budget
            )
            let scope = try await liveInventory(in: name, repairing: false)
            plan = try await scope.plan(in: project)
            if let partition = scope.partition {
                isolation[name] = .services(partition)
            }
        }
        if let issue = plan.issue { throw issue }
        // The snapshot predates reconciliation. Existing controllers have
        // already settled it and may have released their leases in this pass.
        await plan.retainNetworkWork(
            observed: snapshot,
            networkReady: true,
            excluding: Set(previousControllers.map(ObjectIdentifier.init))
        )
        return plan
    }

    private func verifyRecovery(
        _ result: consuming AppliedRecovery,
        in final: NetworkSnapshot,
        handoff: ShutdownTarget?,
        session: Generation
    ) async throws -> Output {
        let targets = result.targets
        var failures = [String]()
        var members = [Controller]()
        for name in targets {
            if let restriction = isolation[name] {
                failures.append("\(name): \(restriction.issue)")
            }
            if let project = workspaces[name] {
                members += await project.targets([])
            }
        }
        let verified = try await result.verify(
            in: final,
            store: store,
            members: members,
            additionalFailures: failures
        )
        let completed = verified.targets
        if let original = handoff {
            guard !needsNetworkReset, final.session == session, let ready = recoveredSession else {
                throw Problem("Unconfirmed recovery session")
            }
            if let vacancy = VacantShutdown(original) {
                guard try await finalNotices(for: vacancy, in: final).isEmpty else {
                    throw Problem("Shutdown acknowledgements pending")
                }
            }
            try HomeRecovery.complete(
                original,
                recovered: verified,
                in: store,
                session: ready,
                unavailable: Set(isolation.keys),
                builderInUse: await builder?.ownsNetwork == true
            )
            explicitReview = ExplicitReview()
            startupReview = nil
            startupRecovery = nil
        }
        return clients.render(.lines(completed.map { "\($0) recovered" }))
    }


}


/// With no original recipients there can be no explicit receipt. Vacancy
/// authorizes only a session check and must still hold at completion.
private struct VacantShutdown: Sendable {
    private let target: ShutdownTarget

    init?(_ target: ShutdownTarget) {
        guard target.requiresVacantHome else { return nil }
        self.target = target
    }

    func finalNotices(in store: any LifecycleStorage) -> Set<PendingAcknowledgement>? {
        let work = store.durableWork()
        guard target.revision != nil, (0...3).contains(target.attempt),
            target.identities?.isEmpty == true, target.retired?.isEmpty != false, work.shutdown == target
        else { return nil }
        return work.finalNotices
    }

    func accepts(_ state: NetworkSnapshot, accountingFor notices: Set<PendingAcknowledgement>) -> Bool {
        guard
            state.receipts.keys.allSatisfy({
                notices.contains(PendingAcknowledgement(instance: state.instance, transaction: $0))
            })
        else { return false }
        let owners = Set(state.registrations.keys).union(state.names.keys)
            .union(state.leases.keys).union(state.bindings.keys)
        return owners.isSubset(of: [.builder])
            && state.transactions.isEmpty && state.preparations.isEmpty
            && state.provisional.isEmpty && state.declarations.isEmpty && state.protectedSubnets.isEmpty
            && state.exclusions.isEmpty && state.issues.isEmpty && state.conflicts.isEmpty
            && state.retryable.isEmpty
    }
}


/// Only the holder of the session claim may perform a handoff.
private struct SessionReview: ResourceReconciliation {
    let daemon: Daemon
    let holding: [Resource]
    let permission: NetworkObservationPermit?
    let verification: ShutdownTarget?
    var observation: NetworkInspection?

    func nextProposal() -> ResourceQueue.Key? { observation == nil ? .networkSession : nil }

    mutating func apply(_ key: ResourceQueue.Key) async throws {
        guard key == .networkSession, observation == nil else { throw Problem("Stale session observation") }
        try Task.checkCancellation()
        observation = try await daemon.reviewSession(
            holding: holding,
            permission: permission,
            verification: verification
        )
    }

    func resolve() throws -> NetworkInspection {
        guard let observation else { throw Problem("Missing session observation") }
        return observation
    }
}


/// A preparation permit identifies the original request and expires with
/// it. It has no launch authority and cannot select a different project.
private struct ProjectInventoryReview: ResourceReconciliation {
    let daemon: Daemon
    let command: CommandPreparation
    let permission: PreparationPermit
    let snapshot: NetworkSnapshot
    let key: ResourceQueue.Key
    var reviewed = false

    func nextProposal() -> ResourceQueue.Key? { reviewed ? nil : key }

    mutating func apply(_ proposal: ResourceQueue.Key) async throws {
        guard nextProposal() == proposal,
            proposal == .projectInventory(command.project, permission.projectID)
        else { throw Problem("Stale project observation") }
        let members = try await daemon.inventoryForReview(command, snapshot: snapshot, permission: permission)
        try await NetworkPrerequisites.observe(members, in: snapshot, for: command, using: permission)
        reviewed = true
    }

    func resolve() throws {
        guard reviewed else { throw Problem("Missing project observation") }
    }
}
