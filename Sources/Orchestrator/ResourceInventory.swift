import CaseKinds
import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

struct ResourceInventory: Sendable {
    let definition: ProjectSpec
    let reservations: NetworkReservations
    let images: [ImageUse]
    let ordered: [Controller]
    var identities = [String: ContainerID]()
    var stops: VerifiedStops?
    var previous: [Owner: [Link]] = [:]
    var network: NetworkDefinition?
    var issue: Problem?

    /// Take the connected components that share a NIC, a dependency
    /// edge or a host port. Registration remains project-wide in networkd.
    var poolParticipants: Set<String> {
        let services = definition.services
        var connected = Set(services.keys.filter { services[$0]?.networks.isEmpty == false })
        var previous: Set<String>
        repeat {
            previous = connected
            let ports = Set(connected.flatMap { services[$0]?.ports.map(\.endpoint) ?? [] })
            for (name, service) in services {
                if connected.contains(name) || !connected.isDisjoint(with: service.dependsOn)
                    || service.ports.contains(where: { ports.contains($0.endpoint) })
                {
                    connected.insert(name)
                    connected.formUnion(service.dependsOn.filter { services[$0] != nil })
                }
            }
        } while previous != connected
        return connected
    }

    func selecting(_ names: Set<String>, needsNetwork: Bool) -> Self {
        Self(
            definition: ProjectSpec(
                name: definition.name,
                services: definition.services.filter { names.contains($0.key) }
            ),
            reservations: needsNetwork ? reservations : NetworkReservations(),
            images: images.filter { names.contains($0.service) },
            ordered: ordered.filter { names.contains($0.owner.service) },
            identities: identities.filter { names.contains($0.key) },
            stops: stops,
            previous: previous.filter { names.contains($0.key.service) },
            network: needsNetwork ? network : nil,
            issue: issue
        )
    }

    /// Losing a NIC does not retire the allocation. Record the need for
    /// observation before narrowing the set of services selected for launch.
    func retainNetworkWork(
        observed: NetworkSnapshot?,
        networkReady: Bool,
        excluding settled: Set<ObjectIdentifier> = []
    ) async {
        for member in ordered where !settled.contains(ObjectIdentifier(member)) {
            if !networkReady || observed?.leases[member.owner] != nil
                || observed?.bindings[member.owner] != nil
            {
                await member.markNetworkUnobserved()
            }
        }
    }

    @CaseKind
    enum Mode {
        case startup
        case retry(HostRetries.Due)
        case reconcile(RestorationBudget)

        var budget: RestorationBudget {
            switch self {
            case .startup, .retry: .automatic
            case .reconcile(let budget): budget
            }
        }

        var automatic: Bool { budget.isAutomatic }

        func selection(for owner: Owner) -> (previous: RestorationAttempt?, atStartup: Bool)? {
            switch self {
            case .startup: (nil, true)
            case .reconcile: (nil, false)
            case .retry(let pending): pending[owner].map { ($0, false) }
            }
        }
    }

    struct Result {
        private(set) var retry = [Owner: RestorationAttempt]()
        private var waiting = [String]()
        var errors = [String]()
        var conflicts = [String: Problem]()
        var prerequisites = [Owner: RestorationAttempt]()
        var waits = [Owner: AllocationWait]()

        var failures: [String] { errors + waiting }

        struct DependencyWait {
            let owner: Owner
            let attempt: RestorationAttempt
            let missing: [Owner]
        }

        /// Record the dependency before returning an unused lease. A failed
        /// return does not settle the independently owned replacement.
        private(set) var dependencies = [DependencyWait]()

        mutating func wait(
            _ owner: Owner,
            attempt: RestorationAttempt,
            for missing: [Owner]
        ) {
            guard let first = missing.first else { return }
            dependencies.append(DependencyWait(owner: owner, attempt: attempt, missing: missing))
            report(owner, Problem("Restart waiting for \(first.service)"))
        }

        mutating func report(_ owner: Owner, _ error: Error, retrying attempt: RestorationAttempt? = nil) {
            let message = "Cannot restore \(owner.project)/\(owner.service): \(error)"
            if let attempt {
                retry[owner] = attempt
                waiting.append(message)
            } else {
                errors.append(message)
            }
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }

    struct Classified: Sendable {
        let mode: Mode
        let registry: InventoryRegistry
        let observation: InventoryRegistry.Observation

        func settle(
            notifying notices: AsyncStream<InventoryRegistry.Notice>.Continuation? = nil
        ) async throws -> Result {
            try await registry.reconcile(observation, notifying: notices)
        }
    }

    static func classify(
        _ plans: [Self],
        networks: any NetworkService,
        mode: Mode,
        networkReady: Bool = true,
        observed: NetworkSnapshot? = nil,
        startup: NetworkSession.Ready? = nil
    ) async throws -> Classified {
        // An unreadable declaration has no authority to update address pools.
        let candidates = plans.filter { $0.issue == nil }
        let conflicts = try await InventoryRegistry.conflicts(in: candidates)
        let valid = candidates.filter { conflicts[$0.definition.name] == nil }
        if case .reconcile = mode, valid.isEmpty, let name = conflicts.keys.sorted().first,
            let issue = conflicts[name]
        {
            throw issue
        }
        let registry = try InventoryRegistry(valid)
        if case .startup = mode {
            for plan in valid { await plan.retainNetworkWork(observed: observed, networkReady: networkReady) }
        }
        var batch = AllocationInventory(
            registry: registry,
            mode: mode,
            networkReady: networkReady,
            observed: observed,
            startup: startup,
            plans: valid,
            network: NetworkResource(networks),
            stops: Dictionary(
                uniqueKeysWithValues: valid.compactMap { plan in
                    plan.stops.map { (plan.definition.name, $0) }
                }
            ),
            members: valid.flatMap(\.ordered),
            epoch: observed.map(NetworkEpoch.init)
        )
        batch.outcome.conflicts = conflicts
        batch.outcome.errors =
            plans.compactMap { $0.issue?.description }
            + conflicts.map { "\($0.key): \($0.value)" }.sorted()
        let queue = batch.members.first?.launches.resources ?? ResourceQueue()
        let observed = try await batch.converge(on: queue)
        return Classified(mode: mode, registry: registry, observation: observed)
    }
}


/// The network owner publishes observations for a whole address pool.
/// It cannot admit candidates, dispatch VMs or wait for a VM outcome.
private struct AllocationInventory: ResourceReconciliation {
    let registry: InventoryRegistry
    let mode: ResourceInventory.Mode
    let networkReady: Bool
    let observed: NetworkSnapshot?
    let startup: NetworkSession.Ready?
    let plans: [ResourceInventory]
    let network: NetworkResource
    let stops: [String: VerifiedStops]

    private func interrupted(_ owner: Owner) -> Set<ContainerID> {
        guard let target = stops[owner.project]?.targets[owner.service] else { return [] }
        return [target]
    }
    let members: [Controller]
    var epoch: NetworkEpoch?

    var outcome = ResourceInventory.Result()
    var attempts = [Owner: RestorationAttempt]()
    var registrations = [Owner: NetworkRegistration]()
    var slots = [Owner: AllocationReservation]()


    enum Proposal: Sendable {
        case container(ContainerID)
        case network(ProjectID)
        case allocation(ContainerID)
        case addressPool
    }

    // The entire address pool must be accounted for before submitting a
    // batch. Containers otherwise depend only on their own observed facts.
    struct Demand: Sendable {
        let previous: RestorationAttempt?
        let atStartup: Bool
        let attempt: RestorationAttempt?
    }

    var demands = [Owner: Demand]()
    var returns = [Owner: AllocationRelease]()
    var observations = Set<Owner>()
    var definitions = Set<String>()
    var reservations = Set<Owner>()
    var allocation: [Owner: Swift.Result<Lease, any Error>]?
    var ready = [Owner: RestorationAttempt]()

    func nextProposal() throws -> Proposal? {
        for member in members where !observations.contains(member.owner) {
            return try .container(registry.id(member))
        }
        if let member = members.first(where: { demands[$0.owner] != nil || returns[$0.owner] != nil }) {
            return try .allocation(registry.id(member))
        }
        if networkReady {
            for plan in plans where plan.network != nil && !definitions.contains(plan.definition.name) {
                if plan.ordered.contains(where: { outcome.waits[$0.owner] != nil }),
                    !plan.ordered.contains(where: { attempts[$0.owner] != nil })
                {
                    continue
                }
                guard let uid = plan.network?.declaration.id else { throw Problem("Missing declaration") }
                return .network(uid)
            }
            for member in members where attempts[member.owner] != nil && !reservations.contains(member.owner)
            {
                return try .allocation(registry.id(member))
            }
        }
        if allocation == nil { return .addressPool }
        for member in members where attempts[member.owner] != nil {
            return try .allocation(registry.id(member))
        }
        return nil
    }

    mutating func apply(_ proposal: Proposal) async throws {
        try Task.checkCancellation()
        switch proposal {
        case .container(let id):
            let member = try await registry.current(id)
            try await observe(member)
            observations.insert(member.owner)

        case .network(let id):
            guard let plan = plans.first(where: { $0.network?.declaration.id == id }),
                let definition = plan.network
            else { throw Problem("Network declaration missing") }
            do {
                let state = try await network.reconcile(definition)
                try epoch?.verify(state)
                epoch = NetworkEpoch(state)
                for member in plan.ordered { registrations[member.owner] = state.registrations[member.owner] }
            } catch {
                for member in plan.ordered where await member.restoreBoot?.spec.networks.isEmpty == false {
                    await preparationFailed(error, for: member, observed: observed)
                }
            }
            definitions.insert(plan.definition.name)

        case .allocation(let id):
            let member = try await registry.current(id)
            let owner = member.owner
            if let demand = demands.removeValue(forKey: owner) {
                await evaluateAllocation(for: member, demand: demand)
            } else if let claim = returns.removeValue(forKey: owner) {
                do { try await claim.deliver(to: member) } catch { outcome.report(owner, error) }
            } else if let allocation {
                try await accept(allocation[owner], for: member)
            } else {
                try await reserve(for: member)
            }

        case .addressPool:
            let fixed = Dictionary(uniqueKeysWithValues: plans.map { ($0.definition.name, $0.reservations) })
            let previous = plans.reduce(into: [Owner: [Link]]()) { $0.merge($1.previous) { old, _ in old } }
            let batch = AllocationBatch(
                projects: plans.map(\.definition),
                reservations: fixed,
                previous: previous,
                epoch: epoch
            )
            allocation = await network.allocate(batch, reservations: slots, networkReady: networkReady)

        }
    }

    func resolve() -> InventoryRegistry.Observation {
        .init(outcome: outcome, ready: ready)
    }

    private mutating func reserve(for member: Controller) async throws {
        let key = member.owner
        guard let attempt = attempts[key] else { throw Problem("No allocation demand") }
        do {
            slots[key] = try await member.reserveRestorationAllocation(
                attempt,
                registration: registrations[key],
                budget: mode.budget
            )
        } catch {
            await preparationFailed(error, for: member, observed: observed)
        }
        reservations.insert(key)
    }

    private mutating func accept(
        _ reply: Swift.Result<Lease, any Error>?,
        for member: Controller
    ) async throws {
        let key = member.owner
        guard let attempt = attempts.removeValue(forKey: key) else { throw Problem("Missing attempt") }
        let result = reply ?? .failure(Problem("Missing allocation"))
        do {
            if try await member.receiveRestoration(result, for: attempt, registration: registrations[key]) {
                ready[key] = attempt
            }
        } catch {
            // A transport error can follow a successful allocation. The owner
            // has already fenced that request or retained its cancellation.
            // A new acquisition must use the remaining durable allowance.
            if mode.automatic, slots[key] != nil {
                outcome.waits[key] = try? await member.restorationWait(for: attempt.target)?.wait
                outcome.report(key, error, retrying: outcome.waits[key] == nil ? nil : attempt)
            } else {
                outcome.report(key, error, retrying: error is HostUnavailable ? attempt : nil)
            }
        }
    }


    private mutating func observe(_ member: Controller) async throws {
        guard let (previous, atStartup) = mode.selection(for: member.owner) else { return }
        do {
            let attempt = try await member.planRestoration(
                afterDaemonRestart: atStartup,
                interrupted: interrupted(member.owner),
                resuming: previous
            )
            demands[member.owner] = Demand(previous: previous, atStartup: atStartup, attempt: attempt)
        } catch {
            if let previous, await !member.releaseExhausted {
                outcome.prerequisites[member.owner] = previous
            }
            outcome.report(member.owner, error)
        }
    }

    private mutating func evaluateAllocation(for member: Controller, demand: Demand) async {
        let previous = demand.previous
        let atStartup = demand.atStartup
        let attempt = demand.attempt
        do {
            let needsObservation = await member.needsNetworkObservation
            var observation = atStartup || needsObservation ? observed : nil
            if networkReady {
                do {
                    if try await member.reconcileNetworkWork(beforeLaunch: attempt != nil) {
                        observation = nil
                    } else if atStartup, let prior = observation, prior.bindings[member.owner] != nil {
                        observation = try await member.coldAttachmentObservation(prior)
                    } else if previous != nil, let observation, needsObservation {
                        try await member.reconcileAttachment(observation)
                    }
                } catch let delay as NetworkRetryDeferred {
                    guard let attempt else { throw delay }
                    let saved = try member.allocationWait(attempt.target)
                    outcome.waits[member.owner] = AllocationWait(
                        until: max(delay.until, saved?.until ?? delay.until),
                        final: saved?.final ?? false
                    )
                    outcome.report(member.owner, delay, retrying: attempt)
                    return
                }
            }
            if let attempt {
                if mode.automatic, await member.restoreBoot?.spec.networks.isEmpty == false,
                    let wait = try member.allocationWait(attempt.target),
                    wait.until > member.clock.wallNow
                {
                    outcome.waits[member.owner] = wait
                    outcome.report(
                        member.owner,
                        Problem("Network allocation deferred"),
                        retrying: attempt
                    )
                    return
                }
                attempts[member.owner] = attempt
            } else if previous == nil {
                returns[member.owner] = try await member.confirmInactiveRestoration(
                    afterDaemonRestart: atStartup,
                    interrupted: interrupted(member.owner),
                    observed: observation,
                    startup: startup
                )
            }
        } catch {
            if let previous, await !member.releaseExhausted {
                outcome.prerequisites[member.owner] = previous
            }
            outcome.report(member.owner, error)
        }
    }

    private mutating func preparationFailed(
        _ error: Error,
        for member: Controller,
        observed: NetworkSnapshot?
    ) async {
        if let pending = attempts.removeValue(forKey: member.owner) {
            outcome.prerequisites[member.owner] = pending
        }
        outcome.report(member.owner, error)
        // Detach can precede definition. Its surviving lease still needs an
        // owner even if no new acquisition was sent.
        guard let observed, await member.needsNetworkObservation else { return }
        do { try await member.recoverStoppedNetwork(observed: observed) } catch {
            outcome.report(member.owner, error)
        }
    }
}
