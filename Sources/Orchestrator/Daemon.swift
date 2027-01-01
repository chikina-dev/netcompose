import CaseKinds
import Domain
import Foundation
@_spi(DaemonHost) @_spi(Orchestration) import Lifecycle
import NetworkAPI
import Session

package actor Daemon {
    // A failed metadata read leaves only these pinned stop targets. The
    // queue carries an ID and cannot follow the service name to a new VM.
    private var pinnedStops = [UUID: [Controller]]()
    private let receiver: CommandRegistry
    private let decisionDelivery: DecisionDelivery
    private let imageDelivery: ImageDelivery
    private var projectReader: Task<Void, Never>?
    let store: any LifecycleStorage
    var inbox = OperationInbox()
    func followsForeground(_ id: UUID) -> Bool { inbox.followsForeground(id) }
    var pendingDeliveries: Set<UUID> { projects.pendingDeliveries }
    var submittedProjects: Set<UUID> { projects.queued }
    private var imageClaim: OperationScope?
    var imageReader: UUID? { imageClaim?.command?.action == .up ? imageClaim?.id.value : nil }
    private var projects = ProjectQueue()
    var waitingOperations: Set<UUID> { projects.queued.union(inbox.waiting) }
    func ownsSubmission(_ id: UUID) -> Bool { projects.owns(id) }
    private var startup: StartupProjects
    private let inheritedAtStartup: Result<[String: ColdDecisions], Error>
    private(set) var inheritedDecisions = [String: ColdDecisions]()
    private let interfaces: InterfaceReport
    let catalog: any ImageService
    let runtime: ProjectRuntime
    let networkObserver: any NetworkObservation
    let builder: (any BuilderLifecycle)?
    let clock: any LifecycleClock

    private(set) var workspaces = [String: Workspace]()
    var isolation: [String: ProjectIsolation] {
        get { launches.isolation }
        set { launches.isolation = newValue }
    }
    var isolated: [String: Problem] { isolation.mapValues(\.issue) }
    let launches: LaunchScope
    private(set) var lifecycle = DaemonLifecycle.starting
    var closing: Bool { lifecycle == .draining || lifecycle == .stopped || launches.isClosed }
    var serving: Bool { lifecycle.decide(.request) == .allow && !launches.isClosed }

    var hostSchedule = HostWork.idle
    var poolReview: UUID?
    var hostWork: HostWork {
        get { retryObservers.isEmpty ? hostSchedule : .running }
        set { hostSchedule = newValue }
    }
    var retryObservers = [UUID: Task<Void, Never>]()
    var hostRetries = HostRetries()
    var startupReview: StartupReview?
    var startupRecovery: StartupRecovery?
    var startupAuthority: ShutdownTarget? {
        guard case .reserved(let target) = startupRecovery else { return nil }
        return target
    }
    var recoveredSession: NetworkSession.Ready?
    var explicitReview = ExplicitReview()
    var homeAvailable: Bool { admission.idle }
    var networkAdmission = NetworkAdmission.pending(nil)
    var needsNetworkReset: Bool { networkAdmission.requiresHandoff }
    var recovery: RecoveryScope? { admission.recovery }
    let timers = TaskScope()
    private(set) var reviews: ReconciliationScheduler?
    var waitingReviews = Set<ReconciliationTarget>()
    var exclusions = [UUID: SubnetExclusion]()
    var confirmations = [TransactionID: Confirmation]()
    var retirementDeadlines = [ContainerID: RetirementDeadline]()

    var admission = Admission()
    let clients: any ClientDelivery
    private var attachments = ForegroundHandoffs()
    private var stops = StopOperations()
    private var shutdownTask: Task<Void, Error>?
    private var startupTask: Task<Void, Error>?

    func isBusy(_ resource: Resource) -> Bool { admission.contains(resource) }

    package init(
        home: PreparedHome,
        imageDelivery: ImageDelivery,
        clients: sending any ClientDelivery,
        interfaces: @escaping InterfaceReport,
        runtime: any RuntimeFactory,
        catalog: any ImageService,
        launches: LaunchScope,
        builder: (any BuilderLifecycle)? = nil,
        clock: any LifecycleClock = ContinuousClock()
    ) {
        self.clock = clock
        self.builder = builder
        self.launches = launches
        self.receiver = CommandRegistry(lookup: home.storage, decisions: home.decisions, clock: clock)
        self.decisionDelivery = home.decisionDelivery
        self.imageDelivery = imageDelivery
        self.store = home.storage
        self.startup = home.projects
        self.inheritedAtStartup = home.startupDecisions
        self.clients = clients
        self.interfaces = interfaces
        self.runtime = ProjectRuntime(runtime, launches: launches)
        networkObserver = runtime.networkService
        self.catalog = catalog
        launches.routeContainerDeadlines { [weak self, timers] owner, id, deadline in
            timers.track { [weak self] in
                await self?.scheduleReview(.container(owner, id), at: deadline)
            }
        }
    }

    func deliverRestart(_ controller: Controller, token: RestartTicket) async {
        let owner = controller.owner
        guard !closing, let workspace = workspaces[owner.project] else { return }
        if admission.blocksRetry(owner) {
            await controller.deferNetworkRetry(token)
            return
        }

        let target: ProjectTicket
        do {
            target = try ProjectTicket(restarting: owner, in: store)
            try isolation[owner.project]?.verify([owner.service], in: target.membership)
        } catch {
            await controller.deferNetworkRetry(token)
            return
        }
        guard let current = target.generation.bindings[owner.service]?.id else {
            // An empty store is not evidence that a successor has taken over.
            await controller.deferNetworkRetry(token)
            return
        }
        guard current == token.container else {
            await controller.retireRetry(token)
            return
        }

        let operation = admission.register(CommandPreparation(retrying: owner), ticket: target, at: clock.now)
        defer { admission.finish(operation) }
        guard await controller.acceptsNetworkRetry(token), let boot = await controller.savedBoot else {
            return
        }
        let resources = [await workspace.resource(for: [owner.service], action: .start)]

        do {
            if !boot.spec.networks.isEmpty {
                try await prepareRetrySession(operation)
            }
            try await enter(
                resources,
                action: operation.command?.action,
                cancellable: true,
                operation: operation
            )
            defer { leave(resources) }
            guard !closing, !Task.isCancelled, workspaces[owner.project] === workspace,
                (try? await workspace.existing(owner.service)) === controller
            else { return }

            let permit = try operation.admit(in: store, resources: resources, clock: clock)
            await PolicyLaunch.retry(controller, ticket: token, command: permit)
        } catch {
            // An expired scope cannot change the exit's preparation window.
            guard !closing, !operation.expiredBeforeAdmission else { return }
            await controller.deferNetworkRetry(token)
        }
    }

    func workspace(_ name: String, reloading: Bool = false) -> Workspace {
        if !reloading, let existing = workspaces[name] { return existing }

        let workspace = Workspace(
            project: name,
            store: store,
            runtime: runtime,
            launches: launches,
            clock: clock
        )
        workspaces[name] = workspace
        return workspace
    }


    func abandonUnowned(
        _ id: TransactionID,
        in project: String,
        matching identity: ProjectID
    ) async throws -> Bool {
        guard await launches.resources.version(of: .project(id)) == nil else { return false }
        guard serving, !Task.isCancelled, inheritedDecisions[project]?.contains(id) != true else {
            return false
        }
        let file = try store.files(project: project, service: "recovery")
        guard let candidate = try file.outstandingOperations().first(where: { $0.change.id == id }),
            !candidate.committed, candidate.needsOwnerReview(activeRequests: submittedProjects)
        else { return false }

        try file.withdrawAbandoned(id, project: identity)
        return true
    }

    private func checkProject(_ request: any CommandInput) throws {
        switch request.command {
        case .imageList, .loadImage, .health: return
        case .prepareImages(let definition, _, _):
            if let error = isolated[definition.name] { throw error }
        default: try isolation[request.project]?.check(request, store: store)
        }
    }

    package func restore() async throws {
        let projects = startup
        startup.removeAll()
        try await classify(projects)
    }

    func restore(_ projects: StartupProjects) async throws {
        try await classify(projects)
        try await startupTask?.value
    }

    private func classify(_ projects: StartupProjects) async throws {
        guard !closing, lifecycle == .starting, admission.beginRecovery(.home) else {
            throw Problem("Startup already completed or interrupted")
        }
        var poolOwnsScope = false
        defer {
            if !poolOwnsScope {
                launches.finishStartup()
                finishRecovery()
            }
        }
        inheritedDecisions = try inheritedAtStartup.get()
        try recoverOperations()
        let batch = try await launches.run { try await self.classifyProjects(projects) }
        try Task.checkCancellation()
        guard !launches.isClosed else { throw CancellationError() }
        if let batch {
            let grant = try await acceptInventory(batch.classified)
            if batch.hasPool {
                try admission.retainPool(batch)
                poolOwnsScope = true
            }
            startupTask = Task {
                defer { launches.finishStartup() }
                do { try await self.settleStartup(batch, grant: grant) } catch {
                    if !closing {
                        FileHandle.standardError.write(Data("Restoration pending: \(error)\n".utf8))
                    }
                    throw error
                }
            }
        }
        guard lifecycle.apply(.classified) else { throw CancellationError() }
    }

    func scheduler() -> ReconciliationScheduler {
        if let reviews { return reviews }
        let scheduler = ReconciliationScheduler(
            clock: clock,
            tasks: timers,
            discover: { [weak self] scan in await self?.discoverWork(scan) ?? [] },
            inspect: { [weak self] target in await self?.review(target) }
        )
        reviews = scheduler
        return scheduler
    }

    private func scheduleReview(_ target: ReconciliationTarget, at deadline: ContinuousClock.Instant) async {
        guard !closing else { return }
        await scheduler().request(target, at: deadline)
    }

    /// Restoration can register individual deadlines before the first scan.
    package func startReconciliation() async {
        guard serving else { return }
        await scheduler().start()
        // A cold withdrawal can release a creation reservation after the
        // initial inventory. Recheck the same disk and transaction now.
        for target in discoverStagedWork() { await scheduler().request(target) }
        // Startup recovery itself can transfer newly abandoned disks.
        if let pending = try? store.retirements() {
            for item in pending
            where item.canRetry && inheritedDecisions[item.project]?.contains(item.key.operation) == true {
                scheduleRetirement(item.key)
            }
        }
    }

    func beginShutdown() {
        guard lifecycle.decide(.shutdown) == .perform(.close) else { return }
        lifecycle.apply(.shutdown)
        admission.close()
        stops.closeAcceptedWaiters()
        startupTask?.cancel()
        for observer in retryObservers.values { observer.cancel() }
        projects.cancelLaunches()
        clients.disconnect()
        timers.close()
        waitingReviews.removeAll()
        confirmations.removeAll()
        retirementDeadlines.removeAll()
        reviews = nil
        hostWork = .idle
        launches.close()
    }

    func finishRecovery() {
        admission.finishRecovery()
        resumeBackgroundWork()
    }

    package func shutdown() async throws {
        if let shutdownTask { return try await shutdownTask.value }
        beginShutdown()
        let task = Task {
            defer { lifecycle.apply(.drained) }
            try await drain()
        }
        shutdownTask = task
        try await task.value
    }

    private func drain() async throws {
        await builder?.cancel()
        let drained = await launches.close().drain()
        _ = await startupTask?.result
        startupTask = nil
        for observer in retryObservers.values { await observer.value }
        for task in clients.tasks { await task.value }
        for task in stops.tasks { await task.value }
        await timers.drain()
        await withCheckedContinuation { attachments.waitUntilBound($0) }
        var failures = [String]()
        for task in attachments.tasks {
            do { try await task.value } catch { failures.append("Foreground: \(error)") }
        }
        await withCheckedContinuation { admission.drain($0) }
        projects.close()
        inbox.close()
        do { try await stopWorkspaces(drained) } catch { failures.append(String(describing: error)) }
        do { try await builder?.shutdown() } catch { failures.append("Builder: \(error)") }

        await withCheckedContinuation { clients.drain($0) }
        if !failures.isEmpty { throw Problem(failures.joined(separator: ". ")) }
    }

    private func stopWorkspaces(_ drained: consuming DrainedLaunches) async throws {
        try drained.verifyOwner(launches)
        var failures = [String]()
        await withTaskGroup(of: String?.self) { group in
            for (name, project) in workspaces {
                group.addTask {
                    do {
                        try await project.shutdown()
                        return nil
                    } catch { return "\(name): \(error)" }
                }
            }
            for await error in group { if let error { failures.append(error) } }
        }
        if !failures.isEmpty { throw Problem(failures.sorted().joined(separator: ". ")) }
    }


    package func handle(
        _ request: any CommandInput,
        registrations: AsyncStream<UUID>.Continuation? = nil
    ) async -> Output {
        await receive(RequestIntake(request, reply: .single(registrations)))
    }

    private func receive(_ intake: RequestIntake) async -> Output {
        let request = intake.request
        let registrations = intake.registrations
        guard serving else { return Output(code: 1, stderr: "Daemon not serving: \(lifecycle)\n") }
        let session = clients.begin(nil)
        defer { clients.end(session) }
        if request.command.isStop {
            revokeLaunches(in: request.project, targets: request.targets, queuedOnly: true)
        }
        let scope = workspaces[request.project]
        let route: RequestIntake.Route
        do {
            route = try receiver.register(
                intake,
                restartInFlight: admission.hasRestart(in: request.project, targets: request.targets),
                canPinStop: scope != nil
            )
        } catch { return Output(code: 1, stderr: "netcompose: \(error)\n") }

        switch route {
        case .retry(let retry, let command):
            return await registerRetry(retry, command: command, observer: registrations)

        case .pinnedStop(let enrollment):
            let operation = admission.register(enrollment, observer: registrations)
            clients.separate(request)
            pinnedStops[operation.id.value] = await scope?.targets(Array(request.targets)) ?? []
            return await perform(request, operation: operation)

        case .individual(let enrollment):
            let operation = admission.register(enrollment, observer: registrations)
            if request.command.mutation != nil { clients.separate(request) }
            if case .up = request.command {
                return await Task { await perform(request, operation: operation) }.value
            }
            return await perform(request, operation: operation)

        case .shared(let key, let enrollment):
            return await subscribe(intake, key: key, enrollment: enrollment)
        }
    }

    private func subscribe(_ intake: RequestIntake, key: SharingKey, enrollment: Enrollment) async -> Output {
        let request = intake.request
        let client = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shared = clients.register(request, key: key, client: client, continuation: continuation) {
                    id in
                    let operation = admission.register(enrollment, id: OperationID(id))
                    return Task {
                        let result = await self.perform(request, operation: operation)
                        self.clients.finish(id, result: result)
                    }
                }
                admission.watch(shared, observer: intake.registrations)
            }
        } onCancel: {
            if !request.command.isStop { Task { await self.cancelShared(client) } }
        }
    }

    private func cancelShared(_ id: UUID) { clients.cancel(id) }

    private func revokeLaunches(
        in project: String,
        targets: Set<String>,
        queuedOnly: Bool = false,
        owners: [String: Controller.AttachedOwner]? = nil
    ) {
        let revoked = admission.stop(in: project, targets: targets, queuedOnly: queuedOnly, owners: owners)
        for id in revoked {
            clients.separate(operation: id.value)
            projects.cancel(id)
        }
    }

    private func perform(
        _ request: any CommandInput,
        operation: OperationScope
    ) async -> Output {
        guard request.command.isStop else {
            return await registerRequest(request, operation: operation)
        }

        return await withCheckedContinuation { reply in
            let task = Task {
                let result = await self.registerRequest(
                    request,
                    operation: operation
                )
                self.stops.finish(operation.id, result: result)
            }
            stops.register(operation, task: task, reply: reply)
        }
    }

    private func waitForAcceptedStop(_ operation: OperationScope) {
        guard !closing, stops.needsDeadline(operation.id) else { return }
        let timer = timers.track { [weak self, clock] in
            do { try await clock.sleep(until: operation.deadline, tolerance: nil) } catch { return }
            await self?.stopDeadline(operation)
        }
        stops.arm(operation.id, timer: timer)
    }

    private func stopDeadline(_ operation: OperationScope) {
        clients.separate(operation: operation.id.value)
        stops.expire(operation)
    }

    /// Only the operation that acquired the catalog can release it. A
    /// delayed notice must not unlock a newer image writer.
    private func watchImageReads(_ operation: OperationScope, project: String) {
        Task { [weak self, events = operation.imageReads.stream, id = operation.id] in
            for await transaction in events {
                await self?.finishImageReads(id, project: project, transaction: transaction)
            }
        }
    }

    func reviewImageReads(_ id: UUID) throws {
        guard imageReader == id, let project = imageClaim?.command?.project else { return }
        let file = try store.files(project: project, service: "admission")
        for active in try file.outstandingOperations() where active.localTargets == nil {
            finishImageReads(OperationID(id), project: project, transaction: active.change.id)
        }
    }

    private func finishImageReads(_ id: OperationID, project: String, transaction: TransactionID) {
        guard imageClaim?.id == id,
            let file = try? store.files(project: project, service: "admission"),
            (try? file.verifiedImageReads(transaction, request: id.value)) == true
        else { return }
        imageClaim = nil
        leave(.images)
    }

    private func registerRequest(
        _ request: any CommandInput,
        operation: OperationScope,
        interruption: (request: OperationRequest, receipt: StopInterruption)? = nil
    ) async -> Output {
        // Resolving pinned targets and transferring a client to its task
        // can suspend before submission. Never subscribe to a closed queue.
        guard !closing else {
            pinnedStops[operation.id.value] = nil
            release(operation, holding: [])
            return Output(code: 1, stderr: "Daemon shutting down\n")
        }
        let ticket = RequestTicket(
            input: request,
            operation: operation,
            interruption: interruption
        )
        listenForProjects()
        if request.command.mutation == nil {
            return await withTaskCancellationHandler {
                await withCheckedContinuation { reply in
                    guard projects.submit(QueryRequest(ticket: ticket, reply: reply)) else {
                        release(operation, holding: [])
                        reply.resume(returning: Output(code: 1, stderr: "Project queue closed\n"))
                        return
                    }
                }
            } onCancel: {
                ticket.fence.revoke()
            }
        }
        guard let reply = projects.submit(ticket, inbox: &inbox, journal: store) else {
            pinnedStops[ticket.id] = nil
            release(operation, holding: [])
            return Output(code: 1, stderr: "Project queue closed\n")
        }
        return await ticket.read(reply)
    }

    private func prepareProject(_ ticket: RequestTicket) async {
        do {
            let (plan, reservation) = try await reserve(ticket)
            let proposal: ProjectSubmission
            do {
                let observed = await stopTargets(for: ticket)
                guard !closing else { throw CancellationError() }
                proposal = try ProjectSubmission(
                    reservation,
                    observed: observed,
                    plan: plan,
                    store: store,
                    clock: clock
                )
            } catch {
                release(ticket.operation, holding: reservation.grant.resources)
                throw error
            }

            do { try await stage(proposal, for: plan) } catch {
                await finishProject(proposal, outcome: .failure(error))
            }
        } catch {
            pinnedStops[ticket.id] = nil
            projects.finish(ticket.id)
            let response = refusal(error, ticket: ticket)
            inbox.notify(ticket.id, .unavailable(response))
        }
    }

    private func stage(_ proposal: ProjectSubmission, for plan: CommandPlan) async throws {
        guard plan.needsWithdrawal else {
            try projects.stage(proposal, registration: receiver.register(plan))
            return
        }

        let scope = await decisionScope(for: proposal.spec.project)
        guard serving, admission.beginRecovery(scope, holding: proposal.resources) else {
            throw Problem("Busy. Retry down.")
        }
        do {
            let intake = try proposal.permit.withdrawalIntake()
            let registration = try receiver.register(plan, withdrawal: intake)
            try projects.stage(proposal, registration: registration)
        } catch {
            finishRecovery()
            throw error
        }
    }

    private func stopTargets(for ticket: RequestTicket) async -> Set<String> {
        let request = ticket.input
        guard let action = request.command.mutation, action == .down || action == .stop else { return [] }
        if action == .stop { waitForAcceptedStop(ticket.operation) }
        guard request.targets.isEmpty else { return [] }

        let members = await workspaces[request.project]?.targets([]) ?? []
        var observed = Set<String>()
        for member in members where await member.containerID != nil {
            observed.insert(member.owner.service)
        }
        return observed
    }

    private func refusal(_ error: Error, ticket: RequestTicket) -> Output {
        let message = error is CancellationError ? "Request cancelled" : "netcompose: \(error)"
        guard ticket.operation.registered else { return Output(code: 1, stderr: message + "\n") }
        return Output(code: 2, stderr: message + "\n", operationID: ticket.id)
    }

    private func serveQuery(_ ticket: RequestTicket) async -> Output {
        do {
            let (_, reservation) = try await reserve(ticket)
            let resources = reservation.grant.resources
            defer { release(ticket.operation, holding: resources) }

            let permit = try ticket.operation.admit(in: store, resources: resources, clock: clock)
            try checkProject(ticket.input)
            if resources.contains(.images) { try await catalog.recover() }
            try permit.check()
            return try await executeRequest(ticket.input, permit: permit)
        } catch {
            return refusal(error, ticket: ticket)
        }
    }

    private func reserve(_ ticket: RequestTicket) async throws -> (CommandPlan, Admission.Reservation) {
        let request = ticket.input
        let operation = ticket.operation
        var resources = [Resource]()
        do {
            guard !closing else { throw Problem("Daemon shutting down") }
            let plan = try receiver.plan(ticket.selection(in: store, clock: clock))
            if !plan.needsWithdrawal {
                try await requestPrerequisites(request, operation: operation)
            }

            let required = await requiredResources(for: request, operation: operation)
            var interrupted = ticket.interruption
            if interrupted == nil,
                let stop = try receiver.interruption(
                    plan,
                    for: required,
                    active: admission.mutations
                )
            {
                interrupted = try await interrupt(stop, operation: operation)
            }
            let waits = interrupted.flatMap { _ in admission.reserveStop(required, for: operation) }
            if waits == nil {
                try await enter(
                    required,
                    action: request.command.mutation,
                    cancellable: !request.command.isStop,
                    operation: operation
                )
            }
            resources = required
            if required.contains(.images) {
                imageClaim = operation
                if request.command.mutation == .up {
                    watchImageReads(operation, project: request.project)
                }
            }

            if !request.command.isStop { try Task.checkCancellation() }
            guard !closing else { throw Problem("Daemon shutting down") }
            let reservation = try admission.reservation(
                for: ticket,
                holding: required,
                waits: waits ?? ClaimWaits(),
                interruption: interrupted
            )
            return (plan, reservation)
        } catch {
            release(operation, holding: resources)
            throw error
        }
    }

    private func listenForProjects() {
        guard projectReader == nil else { return }
        let notices = projects.notices
        projectReader = Task { [weak self] in
            for await id in notices {
                guard let self else { return }
                await self.scheduleProject(id)
            }
        }
    }

    func scheduleProject(_ id: UUID) {
        guard let delivery = projects.take(id) else { return }
        switch delivery {
        case .query(let query):
            query.ticket.fence.bind(
                Task {
                    let output = await serveQuery(query.ticket)
                    query.reply.resume(returning: output)
                }
            )
        case .prepare(let ticket):
            ticket.fence.bind(Task { await prepareProject(ticket) })
        case .withdraw(let proposal, let receipt):
            proposal.ticket.fence.bind(Task { await resolveWithdrawal(proposal, receipt: receipt) })
        case .register(let proposal):
            proposal.ticket.fence.bind(Task { await registerProject(proposal) })
        case .execute(let accepted):
            accepted.submission.ticket.fence.bind(Task { await deliverProject(accepted) })
        case .observe(let project):
            Task { await settleProject(project) }
        case .resume(let retry):
            Task {
                let response = await reconcileDecision(retry, using: decisionDelivery)
                finishRecovery()
                retry.reply.resume(returning: response)
            }
        }
    }

    private func registerRetry(
        _ retry: DecisionRetry,
        command: any ClientCommand,
        observer: AsyncStream<UUID>.Continuation?
    ) async -> Output {
        let scope = await decisionScope(for: retry.project)
        guard serving, !ownsSubmission(retry.operation), admission.beginRecovery(scope) else {
            return Output(code: 1, stderr: "Busy. Retry the operation.\n")
        }
        do {
            let original = try store.pendingRequest(retry.operation)
            let receipt = try receiver.register(retry, command: command, notifying: observer)
            listenForProjects()
            return await withCheckedContinuation { continuation in
                let request = DecisionResumption(
                    receipt: receipt,
                    original: original,
                    command: command,
                    reply: continuation
                )
                guard projects.submit(request) else {
                    finishRecovery()
                    continuation.resume(
                        returning: Output(code: 2, stderr: "Decision pending\n", operationID: retry.operation)
                    )
                    return
                }
            }
        } catch {
            finishRecovery()
            return Output(code: 1, stderr: "netcompose: \(error)\n")
        }
    }

    private func resolveWithdrawal(_ proposal: ProjectSubmission, receipt: DecisionRegistration) async {
        defer { finishRecovery() }
        do {
            let confirmation = try await reviewWithdrawal(
                receipt,
                holding: proposal.resources,
                using: decisionDelivery
            )
            guard serving else { throw CancellationError() }
            try projects.resume(confirmation)
        } catch {
            await finishProject(proposal, outcome: .failure(error))
        }
    }

    private func registerProject(_ proposal: ProjectSubmission) async {
        defer { pinnedStops[proposal.ticket.id] = nil }
        do {
            guard serving || proposal.spec.action == .stop else { throw CancellationError() }
            let request = proposal.spec
            if !request.command.isStop {
                try checkProject(request)
                try proposal.permit.check()
                try Task.checkCancellation()
                guard !closing else { throw CancellationError() }
            }
            let registration = try await deliverDeclaration(proposal)
            try projects.accept(AcceptedProject(proposal, registration))
        } catch {
            await finishProject(proposal, outcome: .failure(error))
        }
    }

    private func release(_ operation: OperationScope, holding resources: [Resource]) {
        let ownsImages = imageClaim === operation
        if ownsImages { imageClaim = nil }
        leave(ownsImages ? resources : resources.filter { $0 != .images })
        admission.finish(operation)
    }

    /// Only the queue can hand a registered project to the resource owners.
    private func deliverProject(_ accepted: AcceptedProject) async {
        let proposal = accepted.submission
        let registration = accepted.registration
        let ticket = proposal.ticket
        if proposal.spec.action == .down, proposal.operation.boundToTargets {
            await resumeRetirements(
                project: proposal.spec.project,
                selected: proposal.spec.targets,
                authorization: .accepted(proposal.spec.id, issuer: proposal.operation.removalIssuer)
            )
        }
        do {
            let observation = try await registration.enqueue(
                on: launches.resources,
                ticket: ticket,
                exclusions: self,
                signal: projects.notice(ticket.id)
            )
            try projects.watch(
                RegisteredProject(submission: proposal, registration: registration, observation: observation)
            )
        } catch {
            await releaseExclusion(registration.images?.exclusion)
            if case .project(let candidate) = registration.selection { candidate.releaseBindings() }
            await finishProject(proposal, outcome: .failure(error))
        }
    }

    private func settleProject(_ project: RegisteredProject) async {
        let proposal = project.submission
        defer { projects.finishRead(proposal.spec.id) }
        await releaseFinishedMembers(project)
        guard let result = await project.read(), projects.conclude(proposal.spec.id) else {
            return
        }
        let response = Result { try renderReceipt(project, result.get()) }
        await finishProject(proposal, outcome: response)
    }

    /// The operation remains observable until every participant responds.
    /// A completed participant must not keep another command out of its slot.
    private func releaseFinishedMembers(_ project: RegisteredProject) async {
        let proposal = project.submission
        guard proposal.resources.count > 1, proposal.resources.allSatisfy({ $0.executionTarget != nil })
        else { return }

        let finished: Set<String>
        switch project.observation {
        case .services(let group):
            var names = Set<String>()
            for (name, receipt) in zip(group.selection.names, group.receipts) {
                guard let outcome = await receipt.observation() else { continue }
                if case .failure(let error) = outcome {
                    retainUnfinishedResources(error, project: proposal.spec.project)
                }
                names.insert(name)
            }
            finished = names
        case .stops(let group):
            var names = Set<String>()
            for (name, receipt) in zip(group.names, group.receipts) {
                if await receipt.observation() != nil { names.insert(name) }
            }
            finished = names
        default: return
        }
        let advanced = proposal.operation.settle(finished)
        guard !advanced.isEmpty else { return }
        await supersedeHostRetries(after: proposal, limitingTo: advanced)
        relinquish(
            proposal.grant,
            owners: Set(advanced.map { Owner(project: proposal.spec.project, service: $0) })
        )
    }

    private func finishProject(_ proposal: ProjectSubmission, outcome: Result<Output, Error>) async {
        let id = proposal.spec.id
        defer {
            projects.finish(id)
            pinnedStops[id] = nil
            if imageClaim === proposal.operation { imageClaim = nil }
            admission.finish(proposal.operation)
            relinquish(proposal.grant)
        }
        if case .failure(let error) = outcome {
            retainUnfinishedResources(error, project: proposal.spec.project)
        }
        if proposal.spec.action == .up { await discardExpiredRetries(in: proposal.spec.project) }
        await supersedeHostRetries(after: proposal)
        let output = render(outcome)
        if output.code == 0 { startupReview?.requestVerification() }
        if proposal.operation.registered {
            let diagnostics: OperationResponse.Diagnostics?
            if case .failure(let group as ServiceResults) = outcome {
                diagnostics = group.diagnostics
            } else {
                diagnostics = nil
            }
            inbox.capture(
                proposal.spec,
                output: output,
                diagnostics: diagnostics,
                session: proposal.operation.outputSession,
                in: store
            )
            reviewAcceptedTargets(proposal.spec)
        } else {
            inbox.notify(
                id,
                .unavailable(
                    output.code == 0
                        ? Output(code: 1, stderr: "Operation was not admitted\n") : output
                )
            )
        }
    }

    private func interrupt(
        _ plan: OperationRequest,
        operation: OperationScope
    ) async throws -> (request: OperationRequest, receipt: StopInterruption)? {
        let request: any CommandInput = plan
        guard
            let interrupt = try await workspace(request.project).interruptRestart(
                Array(request.targets),
                admitted: operation.membership,
                submission: plan,
                operation: operation
            )
        else {
            return nil
        }
        operation.acceptStop(persisted: interrupt.receipt != nil)
        revokeLaunches(in: request.project, targets: request.targets)
        waitForAcceptedStop(operation)
        return (plan, interrupt)
    }

    private func deliverDeclaration(_ proposal: ProjectSubmission) async throws -> ProjectRegistration {
        let request = proposal.spec
        let permit = proposal.permit
        switch proposal.declaration {
        case .stop:
            return try await stop(
                request,
                using: permit,
                holding: proposal.resources,
                emergency: pinnedStops[proposal.ticket.id]
            )
        case .compose(let definition, let selected, let build, let foreground):
            return try await up(
                definition,
                selected: selected,
                build: build,
                foreground: foreground,
                permit: permit
            )
        case .down(let selected):
            return try await down(request.project, selected: selected, permit: permit)
        case .services(let action, let specs, let selected, let source):
            let project = workspace(request.project)
            let change = try await project.registerChange(
                action,
                specs: specs,
                selected: selected,
                source: source,
                permit: permit
            )
            return ProjectRegistration(owner: .change(project, change))
        }
    }

    private func executeRequest(_ request: any CommandInput, permit: CommandPermit) async throws -> Output {
        if !request.command.isStop { try Task.checkCancellation() }
        guard !closing else { throw CancellationError() }
        switch request.command {
        case .health: return try await health()
        case .imageList:
            let images = try await catalog.list()
            return clients.render(.lines(["IMAGE\tDIGEST"] + images))

        case .loadImage(let path):
            let loaded = try await catalog.load(URL(fileURLWithPath: path), bootstrap: false)
            return clients.render(.lines(loaded.map { "Loaded " + $0 }))

        case .prepareImages(let definition, let intent, let selected):
            let prepared = try await prepareImages(definition, intent: intent, selected: selected)
            return clients.render(.lines(prepared))


        case .up, .foregroundUp, .down, .project, .lifecycle:
            throw Problem("A lifecycle mutation requires admission")
        case .interfaces(let names, let network, let quiet):
            let targets = await workspace(request.project).targets(names)
            return try await interfaces(targets.map(InterfaceSource.init), network, quiet)

        case .status:
            return await projectStatus(request.project)


        case .detached(let args):
            let member = try await workspace(request.project).existing(request.service)
            return try await Output(code: member.execute(args, mode: .detached))

        case .exec(let args):
            return try await workspace(request.project).existing(request.service).exec(args)

        case .execute, .logs:
            throw Problem("A stream is required")
        }
    }


    private func projectStatus(_ name: String) async -> Output {
        while true {
            let project = workspace(name)
            let states = await project.status()
            guard workspaces[name] === project else { continue }
            let waiting = hostRetries.owners.filter { $0.project == name }.map(\.service)
            return clients.render(.status(states, awaitingNetwork: Set(waiting)))
        }
    }


    private func prepareImages(
        _ definition: ProjectSpec,
        intent: ImageIntent,
        selected: [String]
    ) async throws -> [String] {
        let declared = NetworkReservations(
            definition.services,
            unattached: definition.unattachedNetworks ?? []
        )
        return try await keepingAvailable(Set(declared.subnets.values)) { [catalog] in
            try await catalog.prepare(definition, intent: intent, selected: selected)
        }
    }


    private func up(
        _ definition: ProjectSpec,
        selected: [String],
        build: Bool,
        foreground: Bool,
        permit: CommandPermit
    ) async throws -> ProjectRegistration {
        let project = workspace(definition.name)
        try await project.preflightUp(definition.services, selected: selected)
        let targets = try definition.order(roots: selected)
        let connected = targets.contains { definition.services[$0]?.networks.isEmpty == false }
        let building = targets.contains { definition.sources[$0]?.build != nil }
        let ranges = NetworkReservations(definition.services, unattached: definition.unattachedNetworks ?? [])
        let excluded = connected || building ? Set(ranges.subnets.values) : []
        let change = try await project.registerChange(
            .up,
            specs: definition.services,
            selected: selected,
            source: .compose(unattached: definition.unattachedNetworks ?? [], foreground: foreground),
            permit: permit
        )
        let preparation = ProjectImages(
            definition: definition,
            selected: selected,
            build: build,
            ranges: excluded,
            catalog: catalog,
            resolver: runtime.images,
            reserve: { [weak self] ranges in
                guard let self else { throw CancellationError() }
                return try await self.reserveExclusion(ranges)
            },
            permit: permit
        )
        return ProjectRegistration(owner: .change(project, change), images: preparation)
    }


    private func down(
        _ name: String,
        selected: [String],
        permit: CommandPermit
    ) async throws -> ProjectRegistration {
        let project = workspace(name)
        let change = try await project.registerChange(.down, selected: selected, permit: permit)
        let removal = permit.imageCompletion(using: imageDelivery)
        return ProjectRegistration(owner: .change(project, change), imageRemoval: removal)
    }


    private func renderReceipt(_ registered: RegisteredProject, _ receipt: ProjectReceipt) throws -> Output {
        switch registered.expected {
        case .stop(let targets, let pending, let unavailable):
            try targets.verify(receipt.states) { $0 }
            let result = clients.render(.changes(receipt.states))
            if !pending.isEmpty {
                let details = pending.map { "\($0): stop unconfirmed" }.joined(separator: "\n")
                return Output(code: 2, stdout: result.stdout, stderr: details + "\n")
            }
            guard !unavailable else {
                throw Problem("Stop membership unconfirmed for \(registered.submission.spec.project)")
            }
            return result
        case .changes(let targets):
            try targets.verify(receipt.states) { $0 }
            return clients.render(.changes(receipt.states, before: receipt.prepared, after: receipt.removed))
        }
    }


    package func beginStream(_ io: SessionIO, attached: Bool) throws -> UUID {
        guard serving else { throw Problem("Daemon not serving: \(lifecycle)") }
        if attached { attachments.begin(io) }
        return clients.begin(io)
    }

    package func endStream(_ session: UUID, io: SessionIO) {
        attachments.end(io)
        clients.end(session)
    }

    package func observeAttachment(
        _ selection: LogSelection,
        identities: [String: UUID],
        io: SessionIO
    ) -> Task<Void, Error> {
        let session = selection.operation.flatMap { inbox.session($0, matching: identities) }
        let task = Task { [weak self] in
            if let id = selection.operation {
                guard let session else { throw Problem("Unknown foreground session") }
                let end = try await session.observe(io)
                if case .client = end.reason {
                    try await self?.stopAttached(selection, identities: identities)
                }
                try await self?.recordForegroundEnd(end, id: id, matching: identities)
            } else {
                for await event in io.attachmentEnd {
                    if case .client = event {
                        try await self?.stopAttached(selection, identities: identities)
                    }
                }
            }
        }
        attachments.bind(io, to: task)
        return task
    }

    package func logSelection(for request: any CommandInput) throws -> LogSelection {
        guard case .logs(let services, _, let attached) = request.command else {
            throw Problem("Expected a log request")
        }
        try checkProject(request)
        return LogSelection(
            workspace: workspace(request.project),
            services: services,
            matching: request.identities,
            attached: attached
        )
    }

    private func recordForegroundEnd(
        _ end: ForegroundSession.End,
        id: UUID,
        matching identities: [String: UUID]
    ) throws {
        try inbox.recordForegroundEnd(end, id: id, matching: identities)
    }

    @discardableResult
    package func finishForeground(_ output: Output, failure: String? = nil) throws -> Int32 {
        let code = try inbox.finishForeground(output, failure: failure, in: store)
        reviewAcceptedTargets()
        return code
    }

    package func foregroundLaunch(_ request: any CommandInput) async -> (Output, LogSelection?) {
        guard case .foregroundUp = request.command else {
            return (Output(code: 1, stderr: "Expected a foreground request\n"), nil)
        }
        let result = await receive(RequestIntake(request, reply: .foreground))
        guard let id = result.operationID, let identities = result.identities,
            inbox.owns(id, identities: identities)
        else { return (result, nil) }

        let selection = LogSelection(
            workspace: workspace(request.project),
            services: identities.keys.sorted(),
            matching: identities,
            attached: true,
            operation: result.operationID
        )
        return (result, selection)
    }

    package func executeAttached(_ request: any CommandInput, io: SessionIO) async throws -> Int32 {
        guard case .execute(let args, let interactive, let tty) = request.command else {
            throw Problem("Expected an exec request")
        }
        try checkProject(request)
        let member = try await workspace(request.project).existing(request.service)
        let input: Execution.Input = tty ? .terminal : interactive ? .pipe : .none
        return try await member.execute(args, mode: .attached(io, input: input))
    }

    private func stop(
        _ request: any CommandInput,
        using permit: CommandPermit,
        holding resources: [Resource],
        emergency: [Controller]?
    ) async throws -> ProjectRegistration {
        let name = request.project
        let selection = ServiceSelection(request.targets)
        let members: [Controller]
        if let emergency {
            members = emergency
        } else if let project = workspaces[name] ?? permit.membership.map({ _ in workspace(name) }) {
            members = await project.stopTargets(selection, command: permit)
        } else {
            members = []
        }

        let current: ProjectMembership?
        let unavailable: Bool
        do {
            current = try store.membership(project: name)
            unavailable =
                current == nil && (emergency != nil || permit.membership != nil || isolation[name] != nil)
        } catch {
            current = nil
            unavailable = true
        }
        if let current, case .services(let partition) = isolation[name], current.id != partition.projectID {
            throw Problem("Stop membership changed")
        }

        let plan = try await StopPlan.resolve(
            selection: selection,
            original: permit.membership,
            current: current,
            members: members,
            metadataUnavailable: unavailable,
            interrupted: permit.interruptedStop?.receipt
        )
        try permit.check()

        let active = plan.controllers
        var epoch: NetworkEpoch?
        if !active.isEmpty, !unavailable {
            epoch = await requestStopObservation(
                project: name,
                targets: active,
                holding: resources,
                permit: permit
            )
        }

        try permit.check()
        if active.isEmpty, permit.interruptedStop == nil, let missing = plan.unavailable {
            let anchor = try store.files(project: name, service: "stop")
            _ = try permit.recordStop {
                try StopSelection([], in: launches, including: missing, request: $0).submit(
                    to: anchor,
                    in: launches
                )
            }
        }
        let admission = try await runtime.projects.admitPinnedStop(
            active,
            including: plan.unavailable,
            command: permit.observingStop(in: epoch)
        )
        let stopping = Set(active.map { $0.owner.service }).union(
            plan.unavailable?.targets.keys.map { $0 } ?? []
        )
        if !stopping.isEmpty {
            await supersedeHostRetries(in: name, targets: stopping)
        }
        if active.isEmpty, !unavailable, plan.unavailable == nil, permit.interruptedStop == nil,
            plan.withdrawals.isEmpty
        {
            try permit.acceptVacantSelection(in: store)
        }
        if permit.interruptedStop == nil { revokeLaunches(in: name, targets: request.targets) }
        let needsMembership = plan.withdrawals.count != plan.targets.entries.count || plan.withdrawals.isEmpty
        return ProjectRegistration(owner: .stop(plan, unavailable: unavailable && needsMembership, admission))
    }

    package func stopAttached(_ selection: LogSelection, identities: [String: UUID]) async throws {
        guard selection.permitsStop(identities) else { throw Problem("Invalid foreground stop target") }
        let workspace = selection.workspace
        let owners = await foregroundOwners(in: workspace, identities: identities)
        try await stopRemainingOwners(in: workspace, original: owners)
    }

    /// Before admission a partial down may remove a foreground owner.
    /// Re-observation can only shrink the original set. It never replaces
    /// a surviving controller, disk or command revision.
    func stopRemainingOwners(
        in workspace: Workspace,
        original: [String: Controller.AttachedOwner]
    ) async throws {
        var remaining = original
        var initial: ProjectTicket.Generation?
        while !remaining.isEmpty {
            let request = ForegroundStop(project: workspace.project, members: remaining.mapValues(\.identity))
            let ticket = try? ProjectTicket(request, in: store)
            if let prior = initial, let current = ticket?.generation {
                guard prior.project == current.project else { return }
                let unchanged = remaining.filter { prior.revisions[$0.key] == current.revisions[$0.key] }
                if unchanged.count < remaining.count {
                    remaining = unchanged
                    continue
                }
            }
            if initial == nil { initial = ticket?.generation }

            do {
                if let membership = ticket?.membership,
                    remaining.contains(where: { membership[$0.key].id != $0.value.container })
                {
                    throw StopSuperseded()
                }
                try await acceptForegroundStop(request, ticket: ticket, in: workspace, matching: remaining)
                return
            } catch is StopSuperseded {
                let live = await foregroundOwners(in: workspace, identities: request.members)
                let latest = try? ProjectTicket(request, in: store)?.generation
                let survivors = remaining.filter { name, owner in
                    guard live[name]?.container == owner.container else { return false }
                    guard let initial, let latest else { return true }
                    return initial.project == latest.project
                        && initial.revisions[name] == latest.revisions[name]
                }
                if initial == nil, let latest, latest.project != nil {
                    // This is the first verified revision, not a new head
                    // for an owner that already lost an admission race.
                    initial = latest
                    remaining = survivors.filter { live[$0.key]?.hasRuntimeWork == true }
                    continue
                }
                guard survivors.count < remaining.count else { throw StopSuperseded() }
                remaining = survivors
            }
        }
    }

    private func acceptForegroundStop(
        _ request: ForegroundStop,
        ticket: ProjectTicket?,
        in workspace: Workspace,
        matching: [String: Controller.AttachedOwner]
    ) async throws {
        let pinned = request.members
        let command = CommandPreparation(request, action: .stop)
        let operation = admission.register(command, ticket: ticket, at: clock.now)
        var transferred = false
        defer { if !transferred { admission.finish(operation) } }

        // A client disconnect can precede shutdown even if its observer is
        // installed later. Persist the fence before handing off either way.
        let plan = try OperationRequest(
            input: request,
            operation: operation,
            action: .stop,
            observed: Set(pinned.keys),
            now: clock.now,
            wallNow: clock.wallNow
        )
        guard
            let interrupt = try await workspace.interruptRestart(
                Array(pinned.keys),
                matching: matching,
                admitted: ticket?.membership,
                submission: plan
            )
        else { return }
        guard !closing else { return }
        revokeLaunches(in: request.project, targets: Set(pinned.keys), owners: matching)
        operation.acceptStop(persisted: interrupt.receipt != nil)
        transferred = true
        let output = await registerRequest(request, operation: operation, interruption: (plan, interrupt))
        if output.code != 0, !closing { throw Problem(output.stderr) }
    }

    private func foregroundOwners(
        in workspace: Workspace,
        identities: [String: UUID]
    ) async -> [String: Controller.AttachedOwner] {
        let observed = await workspace.attachedTargets(identities)
        guard workspaces[workspace.project] === workspace, !observed.isEmpty else { return [:] }

        // SQLite can open an empty store after a metadata outage. Without
        // an inventory only a pinned runtime obligation can authorize stop.
        let current = try? store.membership(project: workspace.project)
        return observed.filter { name, owner in
            guard let current else { return owner.hasRuntimeWork }
            return current[name].id == owner.container
        }
    }


    // Actor reentrancy permits unrelated work while a VM is starting. Acquire
    // project before images, and keep publication serialized through unpack.
    @CaseKind
    enum RecoveryScope {
        case home
        case projects(Set<String>, ports: Set<String>? = [], participants: [String: Set<String>] = [:])

        func isAvailable(_ resources: some Collection<Resource>) -> Bool {
            switch self {
            case .home: resources.isEmpty
            case .projects(let names, let ports, let participants):
                !resources.contains { resource in
                    if !resource.ports.isEmpty, ports?.isDisjoint(with: resource.ports) != true {
                        return true
                    }
                    guard let name = resource.project, names.contains(name) else { return false }
                    guard case .services(_, let access) = resource, access.kind != .declaration,
                        let owners = participants[name]
                    else { return true }
                    return !owners.isDisjoint(with: access.targets.union(access.dependencies))
                }
            }
        }

        func contains(_ name: String) -> Bool {
            switch self {
            case .home: true
            case .projects(let names, _, _): names.contains(name)
            }
        }
    }

}


extension ServiceCommand {
    var mutation: Action? {
        switch self {
        case .project(let action, _, _), .lifecycle(let action, _): action
        case .up, .foregroundUp: .up
        case .down: .down
        case .prepareImages, .imageList, .loadImage, .health, .status, .interfaces, .logs, .exec,
            .execute, .detached:
            nil
        }
    }

    fileprivate var isStop: Bool { mutation == .stop }
}
