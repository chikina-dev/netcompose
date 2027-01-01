import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// The registry and restored state for exactly one project. Mutation order
/// across requests is controlled by the daemon, including image operations.
actor Workspace {
    let project: String
    nonisolated let publications = ProjectPublications()
    private let store: any LifecycleStorage
    private let runtime: ProjectRuntime
    private let launches: LaunchScope
    private let clock: any LifecycleClock

    private var members: [String: Controller] = [:]
    private var attachedProject: ProjectID?
    private var deferredReopen: ColdDecisions?

    func deferReopen(_ decisions: ColdDecisions) throws {
        guard members.isEmpty, decisions.project == project, deferredReopen == nil else {
            throw Problem("Cannot import decisions into a live workspace")
        }
        deferredReopen = decisions
    }

    init(
        project: String,
        store: any LifecycleStorage,
        runtime: ProjectRuntime,
        launches: LaunchScope,
        clock: any LifecycleClock = ContinuousClock()
    ) {
        self.clock = clock
        self.launches = launches
        self.project = project
        self.store = store
        self.runtime = runtime
    }


    /// The workspace is a lookup by name. A live registry belongs to just
    /// one durable generation, even if another workspace reuses the name.
    private func bindProject() async throws {
        let anchor = try store.files(project: project, service: "admission")
        guard let current = try anchor.projectIdentity() else {
            guard let previous = attachedProject else { return }
            // The last disk may have retired atomically while its physical
            // cleanup is still pending. No old controller may cross that boundary.
            for member in members.values where await member.containerID != nil {
                throw Problem("Project metadata missing for live services: \(project)")
            }
            guard attachedProject == previous, try anchor.projectIdentity() == nil else {
                throw Problem("Project changed during retirement: \(project)")
            }
            attachedProject = nil
            return
        }
        guard attachedProject == nil || attachedProject == current else {
            throw Problem("Stale project registry: \(project)")
        }
        attachedProject = current
    }

    private func register(_ name: String) async throws -> Controller {
        while let current = members[name] {
            let retired = await current.isRetired
            guard members[name] === current else { continue }
            if !retired { return current }
            break
        }

        let files = try store.files(project: project, service: name)
        let controller = try runtime.controller(
            files: files,
            publications: publications,
            launches: launches,
            clock: clock
        )
        members[name] = controller
        publications.membershipChanged()
        return controller
    }

    func missingDependencies(of attempt: RestorationAttempt) -> [Owner] {
        attempt.missingDependencies(in: project) { members[$0]?.availability.available(in: nil) }
    }

    func existing(_ name: String) throws -> Controller {
        guard let member = members[name] else { throw Problem("Unknown service: \(name)") }
        return member
    }


    func planRestoration(
        _ files: [any ManagedStorage],
        validating services: Set<String>? = nil
    ) async throws -> ResourceInventory {
        try await bindProject()
        var saved = [String: Spec]()
        var identities = [String: ContainerID]()
        var previous = [Owner: [Link]]()
        var images = [ImageUse]()
        for file in files {
            try Task.checkCancellation()
            let member = try await register(file.service)
            guard let boot = await member.restoreBoot else { continue }
            saved[file.service] = boot.spec
            identities[file.service] = try file.load()?.id
            previous[member.owner] = try file.previousLinks()
            images.append(ImageUse(project: project, service: file.service, boot: boot))
        }

        let definition = ProjectSpec(name: project, services: saved)
        let order = try definition.order(allowMissing: true)
        let anchor = try store.files(project: project, service: "reservations")
        let stops = try anchor.verifiedStops()
        if let stops, stops.project != attachedProject {
            throw Problem("Project changed while inspecting stops")
        }

        let reservations: NetworkReservations
        do {
            reservations = try anchor.reservations(validating: services)
        } catch {
            // Keep the controllers available to ps, stop and down. Do not
            // allocate from incomplete information or lose image references.
            for name in order { try await existing(name).markNetworkUnobserved() }
            FileHandle.standardError.write(Data("Cannot restore \(project): \(error)\n".utf8))
            return ResourceInventory(
                definition: ProjectSpec(name: project, services: [:]),
                reservations: NetworkReservations(),
                images: images,
                ordered: [],
                issue: Problem("Cannot restore \(project): \(error)")
            )
        }
        return try ResourceInventory(
            definition: definition,
            reservations: reservations,
            images: images,
            ordered: order.map(existing),
            identities: identities,
            stops: stops,
            previous: previous,
            network: anchor.restoreDefinition(
                members: identities,
                services: saved,
                reservations: reservations
            )
        )
    }


    func shutdown() async throws {
        var failures = [String]()
        await withTaskGroup(of: String?.self) { group in
            for (name, member) in members {
                group.addTask {
                    do {
                        try await member.shutdown()
                        return nil
                    } catch { return "\(name): \(error)" }
                }
            }
            for await error in group { if let error { failures.append(error) } }
        }
        if !failures.isEmpty { throw Problem(failures.sorted().joined(separator: ". ")) }
    }


    func preflightUp(_ specs: [String: Spec], selected: [String]) async throws {
        try await bindProject()
        _ = try store.files(project: project, service: "reservations").reservations(validating: nil)
        var active = members
        for (name, member) in members where await member.isRetired { active[name] = nil }
        try await ProjectAdmission.preflightUp(specs: specs, selected: selected, members: active)
    }

    struct Registration: Sendable {
        let selection: AdmittedSelection
        let targets: TargetSet<UUID>
        let action: Action
        let fullRemoval: Bool
        let retiredAtAdmission: Bool
    }

    func registerChange(
        _ action: Action,
        specs: [String: Spec]? = nil,
        selected: [String],
        source: ProjectAdmission.Source = .compose(),
        permit: CommandPermit
    ) async throws -> Registration {
        let bound = try SubmittedCommand(validating: permit, project: project, action: action)
        return try await registerPrepared(
            action,
            specs: specs,
            selected: selected,
            source: source,
            submission: bound
        )
    }

    func registerPrepared(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        source: ProjectAdmission.Source,
        submission: SubmittedCommand<CommandPermit>
    ) async throws -> Registration {
        let permit = submission.permit
        if action != .stop { try await bindProject() }
        if action == .down && !selected.isEmpty {
            _ = try store.files(project: project, service: "reservations").reservations(validating: [])
        }
        for name in specs?.keys.sorted() ?? [] {
            _ = try await register(name)
        }

        let admitted = try await runtime.projects.admit(
            action,
            specs: specs,
            selected: selected,
            members: members,
            source: source,
            submission: submission
        )
        let fullRemoval = action == .down && selected.isEmpty
        let retiredAtAdmission: Bool
        if case .unchanged(let states) = admitted.selection, states.isEmpty, let permit {
            try permit.acceptVacantSelection(in: store)
            retiredAtAdmission = fullRemoval
        } else {
            retiredAtAdmission = false
        }
        return Registration(
            selection: admitted.selection,
            targets: admitted.targets,
            action: action,
            fullRemoval: fullRemoval,
            retiredAtAdmission: retiredAtAdmission
        )
    }

    func reflect(
        _ outcome: Result<[ContainerStatus], Error>,
        registration: Registration
    ) async throws -> [ContainerStatus] {
        let states: [ContainerStatus]
        do {
            states = try outcome.get()
            try registration.targets.verify(states) { $0 }
        } catch let pending as RecoveryPending where pending.allRetired && !pending.needsConfirmation {
            if registration.fullRemoval { try await releaseProject() }
            throw pending
        }
        // Publication already verified the accepted generation. A second
        // read here could lose the foreground handoff after the gate opened.
        if registration.action == .up, case .project(let accepted) = registration.selection,
            attachedProject == nil
        {
            attachedProject = accepted.request.desired?.id
        }
        if registration.fullRemoval {
            if registration.retiredAtAdmission {
                attachedProject = nil
                try await releaseSubnets(budget: nil)
            } else {
                try await releaseProject()
            }
        }
        return states
    }

    private func releaseProject() async throws {
        try store.clearReservations(project: project, expected: attachedProject)
        attachedProject = nil
        try await releaseSubnets(budget: nil)
    }

    func status() async -> [ContainerStatus] {
        await publications.read {
            var rows = [ContainerStatus]()
            for member in targets([]) { rows.append(await member.status) }
            return rows
        }
    }

    /// An explicit stop can arrive before cold restoration has constructed
    /// a controller. Bind only the original, assigned disks. No policy
    /// classification or VM start is part of this lookup.
    func stopTargets(_ selection: ServiceSelection, command: CommandPermit) async -> [Controller] {
        let names = selection.resolve(
            in: Set(members.keys).union(command.membership?.services.keys.map { $0 } ?? [])
        )
        if let original = command.membership, command.interruptedStop == nil,
            let request = command.submission, request.action == .stop, request.project == project,
            request.incarnation == original.id
        {
            for name in names.sorted() where members[name] == nil {
                guard case .assigned(let id) = original[name], request.targets[name] == .some(id) else {
                    continue
                }
                do {
                    try command.check()
                    try await bindProject()
                    guard attachedProject == original.id, members[name] == nil,
                        let current = try store.membership(project: project), current.id == original.id,
                        current[name] == .assigned(id)
                    else { continue }
                    let files = try store.files(project: project, service: name)
                    guard case .available(let record) = try files.inspect(), record.id == id,
                        try !files.hasUnsettledMember(id)
                    else { continue }
                    let member = try await register(name)
                    await member.markNetworkUnobserved()
                } catch {
                    // The pinned target still enters StopPlan as unconfirmed.
                    continue
                }
            }
        }
        return names.sorted().compactMap { members[$0] }
    }

    func targets(_ names: [String]) -> [Controller] {
        members.keys.sorted().filter { names.isEmpty || names.contains($0) }.compactMap { members[$0] }
    }


    func releaseSubnets(budget: RestorationBudget?) async throws {
        let anchor = try store.files(project: project, service: "recovery")
        guard let release = try anchor.pendingRelease() else { return }
        let driver =
            budget.map { anchor.retirement(release, using: runtime.networkService, budget: $0) }
            ?? anchor.initialRetirement(release, using: runtime.networkService)
        let owner = DeclarationRelease(driver: driver)
        try await owner.converge(on: launches.resources, as: .networkRelease(release))
    }

    func requiresNetworkForConfirmation(of targets: [String: ContainerID]) async -> Bool {
        for (name, disk) in targets {
            guard let member = members[name] else { return true }
            if await member.requiresNetworkForConfirmation(of: disk) { return true }
        }
        return false
    }

    func reconcile(
        _ inspection: NetworkInspection?,
        operations: [any ProjectOperation],
        intent: Controller.ReconciliationIntent = .resume,
        within partition: (any RestrictedInventory)? = nil,
        budget: RestorationBudget,
        unavailable: Set<String> = [],
        opening: Bool = false,
        localConfirmation: TransactionID? = nil
    ) async throws {
        let snapshot = inspection?.snapshot
        var controllers: [Controller]
        if let partition {
            try partition.validate(operations)
            let names = Set(partition.permitted.keys)
            controllers = targets([]).filter { names.contains($0.owner.service) }
            let registered = Set(controllers.map(\.owner.service))
            for op in operations {
                guard let targets = op.localTargets, registered.isSuperset(of: targets.keys)
                else { throw Problem("Missing local recovery participant") }
            }
            for member in controllers {
                guard await member.containerID == partition.permitted[member.owner.service]
                else { throw Problem("Local recovery owner changed") }
            }
        } else {
            controllers = targets([])
        }
        let files = try store.files(project: project, service: "recovery")
        let inherited = deferredReopen
        if let id = localConfirmation {
            guard budget.isAutomatic, !opening, inherited?.contains(id) != true,
                let operation = operations.first(where: { $0.change.id == id }),
                let local = operation.independentTargets(among: operations),
                snapshot?.transactions[id] == nil
            else { throw Problem("Unverified local confirmation") }
            if snapshot == nil, await requiresNetworkForConfirmation(of: local) {
                throw Problem("Missing network observation for local confirmation")
            }
            if !operation.committed {
                guard try files.candidate(id).decision == .withdrawing else {
                    throw UnknownDecision(transaction: id)
                }
            }
            controllers = controllers.filter { local[$0.owner.service] != nil }
            guard controllers.count == local.count else { throw Problem("Missing local publication owner") }
            for member in controllers {
                guard await member.containerID == local[member.owner.service] else {
                    throw Problem("Local publication owner changed")
                }
            }
        }
        let disconnected = operations.first {
            opening && $0.localTargets == nil && $0.committed && $0.foreground != nil
        }?.change.id
        let identity = try files.projectIdentity()
        let review = DecisionReview(
            launches: launches,
            queue: launches.resources,
            storage: files,
            identity: identity,
            store: store,
            networks: runtime.networkService,
            driver: files.networkReview(using: runtime.networkService, budget: budget),
            operations: operations,
            localConfirmation: localConfirmation,
            members: controllers,
            inspection: inspection,
            inherited: inherited,
            disconnected: disconnected,
            intent: intent,
            protected: Set(unavailable.map { Owner(project: project, service: $0) })
        )
        let key = identity.map(ResourceQueue.Key.projectReview) ?? .scan(UUID())
        guard try await review.converge(on: launches.resources, as: key) else { return }
        if let localConfirmation {
            launches.declarations.resolved(localConfirmation)
            return
        }
        if let inherited {
            for operation in operations where !operation.committed && inherited.contains(operation.change.id)
            {
                for (name, id) in operation.creating ?? [:] {
                    guard let old = members[name], await old.containerID == id,
                        !(await old.hasGuest),
                        try store.inspect(project: project, service: name).record == nil,
                        members[name] === old
                    else { continue }
                    members[name] = nil
                    publications.membershipChanged()
                }
            }
        }
        deferredReopen = nil
        for operation in operations {
            launches.declarations.resolved(operation.change.id)
        }
        guard let snapshot else { return }
        if !opening {
            await NetworkCoordinator.deliverNotices(
                for: snapshot.instance,
                storage: files,
                networks: runtime.networkService
            )
        }
        try await releaseSubnets(budget: budget)
    }

    @discardableResult
    func interruptRestart(
        _ selected: [String],
        matching identities: [String: Controller.AttachedOwner]? = nil,
        admitted: ProjectMembership? = nil,
        submission: OperationRequest? = nil,
        operation: OperationScope? = nil
    ) async throws -> StopInterruption? {
        let affected = targets(selected)
        var requests = [(Controller, Record)]()
        // A first up may own a reservation before a disk or controller
        // exists. It is fenced by the project decision, never a VM stop.
        let reserved =
            submission?.targets.keys.contains { name in
                if case .reserved = admitted?[name] { return true }
                return false
            } == true
        for member in affected {
            let expected = identities?[member.owner.service]
            guard identities == nil || expected?.identity == member.identity else { continue }
            if let admitted {
                guard admitted.id == attachedProject,
                    case .assigned(let id) = admitted[member.owner.service],
                    await member.containerID == id
                else { continue }
            }
            if let record = try await member.observe(for: .stop).prior {
                guard identities == nil || expected?.container == record.id else { continue }
                requests.append((member, record))
            }
        }
        if let identities {
            // The survey can suspend between services. Never substitute a
            // successor or turn a missing foreground owner into a named stop.
            guard requests.count == identities.count,
                requests.allSatisfy({ members[$0.1.service] === $0.0 })
            else { throw StopSuperseded() }
        }
        guard !requests.isEmpty || reserved else { return nil }
        // Bind the interrupt to the caller before waiting for the restart's
        // mutation slot. Include assigned targets with no live controller.
        // No controller has been fenced during the asynchronous survey.
        // Expiry is a rejection and cannot create a deferred stop.
        if let operation { try operation.validate(at: clock.now) }
        if let submission, submission.expires <= Date() { throw StopAdmissionExpired() }
        var unavailable: VerifiedStops?
        if let submission, let admitted {
            let live = Set(requests.map { $0.1.service })
            let missing = submission.targets.compactMapValues { $0 }.filter {
                !live.contains($0.key) && admitted[$0.key] == .assigned($0.value)
            }
            if !missing.isEmpty {
                unavailable = try VerifiedStops(targets: missing, membership: admitted)
            }
        }

        let selection = try StopSelection(requests, in: launches, including: unavailable, request: submission)
        let admission = try selection.interrupt(
            in: project,
            store: store,
            missingSnapshot: identities != nil && admitted == nil
        )
        let interruption: StopInterruption
        switch admission.result {
        case .success(let saved):
            guard !saved.members.isEmpty else { return nil }
            interruption = .persisted(saved)
        case .failure(let error):
            let pinned = Dictionary(uniqueKeysWithValues: requests.map { ($0.0.identity, $0.1.id) })
            interruption = .unsaved(pinned, error)
        }
        for (member, record) in requests {
            await member.inheritStop(admission, for: record.id)
        }
        return interruption
    }

    func attachedTargets(_ identities: [String: UUID]) async -> [String: Controller.AttachedOwner] {
        var result = [String: Controller.AttachedOwner]()
        for (name, identity) in identities {
            result[name] = await members[name]?.attachedOwner(matching: identity)
        }
        return result
    }
}
