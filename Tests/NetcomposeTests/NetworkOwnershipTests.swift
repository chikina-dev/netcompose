import Domain
import Foundation
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor AcquisitionPeer: NetworkService {
    enum Cut: String, CaseIterable {
        case beforeAcquire, afterAcquire, beforeAdvance, afterAdvance, beforeRelease, afterRelease
    }

    let manager = FakeRuntime().networks
    private(set) var attempts = [NetworkAcquisition]()
    private(set) var cancellations = Set<UUID>()
    private var fault: Cut?
    private(set) var reached = false

    func interrupt(_ cut: Cut?) { fault = cut }

    private func checkpoint(_ cut: Cut) throws {
        guard fault == cut else { return }
        reached = true
        throw Problem("Lost \(cut.rawValue)")
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .acquire(let request):
            attempts.append(request)
            guard fault != nil else { return try await manager.perform(command) }
            try checkpoint(.beforeAcquire)
            try await manager.perform(command)
            try checkpoint(.afterAcquire)
            throw Problem("Lost acquire")
        case .advance(_, let operation, _):
            cancellations.insert(operation)
            try checkpoint(.beforeAdvance)
            let response = try await manager.perform(command)
            try checkpoint(.afterAdvance)
            return response
        case .release:
            try checkpoint(.beforeRelease)
            let response = try await manager.perform(command)
            try checkpoint(.afterRelease)
            return response
        default: return try await manager.perform(command)
        }
    }
}


extension RecoveryContractTests {
    @Test func mixedInterfacesKeepDeclarationAndGuestOrderAcrossStart() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/guestInterfaceOrder"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let left = NetworkConfig(name: "left", subnet: "172.29.231.0/24", internalOnly: true)
        let requests = [
            Attachment(left, ip: "172.29.231.40", mac: "02:42:ac:1d:e7:28"),
            Attachment(NetworkConfig(name: "uplink")),
        ]
        let spec = Spec(image: image, command: ["run"], restart: .unlessStopped, networks: requests)

        for action in [Action.up, .start] {
            if action == .start { _ = try await project.run(.stop, selected: [owner.service]) }
            let states = try await project.run(
                action,
                specs: action == .up ? [owner.service: spec] : nil,
                selected: [owner.service]
            )
            try #require(states.first?.state == .running)
            let current = try await runtime.networks.perform(.inspect)
            let lease = try #require(current.leases[owner])
            let registration = try #require(current.registrations[owner])
            try #require(lease.requests == requests)
            try #require(lease.links.map(\.network) == ["uplink", "left"])
            try #require(lease.links.map(\.guest) == ["eth0", "eth1"])
            try #require(lease.links[1].ip == "172.29.231.40")
            try #require(lease.links[1].mac == "02:42:ac:1d:e7:28")
            try #require(registration.accepts(lease))

            var swapped = Lease(
                instance: lease.instance,
                owner: owner,
                links: Array(lease.links.reversed()),
                requests: requests
            )
            swapped.registration = lease.registration
            try #require(!registration.accepts(swapped))
        }
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true], [false, true])
    func retryRegistrationAfterInterruption(builder: Bool, applied: Bool) async throws {
        let command = builder ? "builder" : "define"
        let timing = applied ? "after" : "before"
        let trial = try Evidence.Trial([
            "boundary/executed/registration/\(command)/\(timing) -> same registration on retry"
        ])
        let manager = FakeRuntime().networks
        let initial = try await manager.perform(.inspect)
        let target = builder ? Owner.builder : owner
        let request: NetworkCommand
        if builder {
            request = .builder(
                try BuilderRegistration(.register, id: BuilderID(), link: Attachment(lan), after: initial)
            )
        } else {
            var desired = Declaration()
            desired.connections["app"] = connected.networks
            desired.containers = ["app": ContainerID()]
            request = .define(.init(project: "demo", declaration: desired, reservations: .init()))
        }

        if applied { _ = try await manager.receive(request, session: initial.session) }
        let prior = try await manager.perform(.inspect)
        try #require((prior.registrations[target] != nil) == applied)
        let result = try await manager.receive(request, session: initial.session)
        let current = try #require(result.registrations[target])
        if applied { try #require(prior.registrations[target] == current) }
        try await #require(throws: Problem.self) {
            try await manager.receive(request, session: Generation())
        }
        let final = try await manager.perform(.inspect)
        try #require(final.registrations == [target: current])
        try #require(final.leases.isEmpty)
        try trial.finish(.passed)
    }


    @Test func retiringLeaseCannotChangeGenerationBeforeItsReceipt() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/retiringLease"])
        let manager = FakeRuntime().networks
        var declaration = Declaration()
        declaration.containers = ["app": ContainerID()]
        declaration.networks["lan"] = NetworkID()
        declaration.connections["app"] = connected.networks
        let defined = try await manager.perform(
            .define(NetworkDefinition(project: "demo", declaration: declaration, reservations: .init()))
        )
        let entry = try #require(defined.registrations[owner])
        let acquired = try await manager.perform(.acquire(.init(registration: entry)))
        let held = try #require(acquired.leases[owner])
        var removal = NetworkChange(project: "demo", requests: [:], removing: [held], retireProject: true)
        removal.base = declaration.revision
        removal.desired = declaration
        _ = try await manager.perform(.prepare(removal))
        try await #require(throws: Problem.self) { try await manager.perform(.advance(entry, UUID())) }
        try #require(try await manager.perform(.inspect).leases[owner] == held)
        _ = try await manager.perform(.commit(removal.id))
        let result = try await manager.perform(.inspect)
        try #require(result.receipts[removal.id]?.decision == .commit)
        try #require(result.leases[owner] == nil && result.registrations[owner] == nil)
        try trial.finish(.passed)
    }

    @Test func delayedRestorationRespectsNewPeerReservations() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/delayedPool"])
        let manager = FakeRuntime().networks
        let lan = NetworkConfig(name: "lan", subnet: "10.2.0.0/29")
        let dynamic = Spec(image: image, command: ["run"], networks: [Attachment(lan)])
        let fixed = Spec(image: image, command: ["run"], networks: [Attachment(lan, ip: "10.2.0.2")])
        var declaration = Declaration()
        declaration.containers = ["app": ContainerID()]
        declaration.networks["lan"] = NetworkID()
        declaration.connections["app"] = dynamic.networks
        let definition = NetworkDefinition(
            project: "demo",
            declaration: declaration,
            reservations: NetworkReservations(["app": dynamic])
        )
        let prior = try await manager.perform(.define(definition))
        let project = ProjectSpec(name: "demo", services: ["app": dynamic])
        var requests = RestorationRequest.requests([project], reservations: [:])
        let registration = try #require(prior.registrations[owner])
        requests[0].registration = registration

        var change = NetworkChange(project: "demo", requests: [:])
        change.base = declaration.revision
        change.desired = declaration
        change.reservations = NetworkReservations(["app": dynamic, "peer": fixed])
        try await manager.perform(.prepare(change))
        try await manager.perform(.commit(change.id))
        let result = try await manager.perform(.restore(requests))
        try #require(result.leases[owner]?.links.first?.ip == "10.2.0.3")
        try trial.finish(.passed)
    }

    @Test func retiredDeclarationRevokesEvenAnIdleRegistration() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/retiredRegistration"])
        let manager = FakeRuntime().networks
        var declared = Declaration()
        declared.containers = ["app": ContainerID()]
        declared.networks["lan"] = NetworkID()
        declared.connections["app"] = connected.networks
        let definition = NetworkDefinition(project: "demo", declaration: declared, reservations: .init())
        let defined = try await manager.perform(.define(definition))
        let prior = try #require(defined.registrations[owner])
        let cleared = try await manager.perform(.declare("demo", [], retiring: declared.id))
        try #require(cleared.registrations[owner] == nil)
        try await #require(throws: Problem.self) {
            try await manager.perform(.acquire(.init(registration: prior)))
        }
        try #require(try await manager.perform(.inspect).leases.isEmpty)
        try trial.finish(.passed)
    }

    @Test func allocationRequiresTheRegisteredIdentity() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/claim -> reject stale identity, generation, network and transaction"
        ])
        let manager = FakeRuntime().networks
        var declared = Declaration()
        declared.containers = ["app": ContainerID()]
        declared.networks["lan"] = NetworkID()
        declared.connections["app"] = connected.networks
        let definition = NetworkDefinition(project: "demo", declaration: declared, reservations: .init())
        let defined = try await manager.perform(.define(definition))
        let registration = try #require(defined.registrations[owner])
        let acquired = try await manager.perform(.acquire(.init(registration: registration)))
        let lease = try #require(acquired.leases[owner])
        try #require(registration.accepts(lease))

        var changed = definition
        changed.declaration.containers?["app"] = ContainerID()
        try await #require(throws: Problem.self) { try await manager.perform(.define(changed)) }
        changed = definition
        changed.declaration.networks["lan"] = NetworkID()
        try await #require(throws: Problem.self) { try await manager.perform(.define(changed)) }

        var obsolete = registration
        obsolete.generation = Generation()
        try #require(!obsolete.accepts(lease))
        var provisional = registration
        provisional.transaction = TransactionID()
        try #require(!provisional.accepts(lease))
        let project = ProjectSpec(name: "demo", services: ["app": connected])
        var requests = RestorationRequest.requests([project], reservations: [:])
        requests[0].registration = obsolete
        let failed = try await manager.perform(.restore(requests))
        try #require(failed.issues[owner] != nil && failed.leases.isEmpty)
        try #require(try await manager.perform(.inspect).leases[owner] == lease)
        try trial.finish(.passed)
    }

    @Test func unknownAllocationCannotBeClaimedByName() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/unregistered -> reject prepare and definition"])
        let manager = FakeRuntime().networks
        let held = try await manager.reserve([owner: connected.networks])
        var desired = Declaration()
        desired.connections["app"] = connected.networks
        desired.containers = ["app": ContainerID()]
        var change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        change.desired = desired
        let definition = NetworkDefinition(project: "demo", declaration: desired, reservations: .init())
        try await #require(throws: Problem.self) { try await manager.perform(.prepare(change)) }
        try await #require(throws: Problem.self) { try await manager.perform(.define(definition)) }
        let state = try await manager.perform(.inspect)
        try #require(state.leases == held && state.registrations.isEmpty && state.transactions.isEmpty)
        try trial.finish(.passed)
    }

    @Test func detachInvalidatesPreviousBindingObservation() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/detach -> invalidate earlier observation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: connected)
        let record = try #require(try files.load())
        let old = try await runtime.networks.perform(.inspect)
        let binding = try #require(old.bindings[owner])
        let network = NetworkCoordinator(runtime: runtime)
        try await #require(throws: Problem.self) {
            try await network.inactiveLease(for: owner, record: record, storage: files, observed: old)
        }
        try await runtime.detach(binding)
        let detached = try await network.inactiveLease(
            for: owner,
            record: record,
            storage: files,
            observed: old
        )
        try #require(detached == binding.lease)
        try await runtime.networks.perform(.attach(binding))
        try await app.shutdown()
        try trial.finish(.passed)
    }

    @Test func cancellationCannotReleaseAnotherTransfer() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/cancel -> preserve replacement and reject late acquire"
        ])
        let runtime = FakeRuntime()
        var desired = Declaration()
        let id = ContainerID()
        desired.containers = ["app": id]
        desired.connections["app"] = connected.networks
        let definition = NetworkDefinition(project: "demo", declaration: desired, reservations: .init())
        let defined = try await runtime.networks.perform(.define(definition))
        let entry = try #require(defined.registrations[owner])
        let pending = NetworkRelease(acquiring: entry)
        let request = NetworkAcquisition(registration: entry)
        try await runtime.networks.perform(.acquire(request))
        let transferred = try await runtime.networks.perform(.advance(entry, UUID()))
        let coordinator = NetworkCoordinator(runtime: runtime)
        try await #require(throws: OwnershipConflict.self) {
            try await coordinator.cancel(pending, for: owner, id: id)
        }
        try await #require(throws: Problem.self) { try await runtime.networks.perform(.acquire(request)) }
        try #require(try await runtime.networks.perform(.inspect).leases == transferred.leases)

        let replacement = FakeRuntime()
        try await NetworkCoordinator(runtime: replacement).cancel(pending, for: owner, id: id)
        try #require(try await replacement.networks.perform(.inspect).leases.isEmpty)
        try trial.finish(.passed)
    }


    @Test(arguments: AcquisitionPeer.Cut.allCases)
    fileprivate func cancellationSurvivesResponseLoss(_ cut: AcquisitionPeer.Cut) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/acquisition/\(cut.rawValue) -> fence and reclaim exactly once"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let peer = AcquisitionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let app = try Controller(files: files, runtime: runtime, clock: ManualClock())
        try await app.apply(.up, spec: connected)
        try await app.apply(.stop)
        let id = try #require(try files.load()?.id)
        await peer.interrupt(cut)
        try await #require(throws: Problem.self) { try await app.apply(.start) }
        try #require(await peer.reached)
        let request = try #require(await peer.attempts.first)
        let pending = try files.pendingNetworkRelease(id)
        let blocked = cut == .beforeAdvance || cut == .beforeRelease
        try #require((pending != nil) == blocked)
        if blocked {
            try await #require(throws: PendingNetworkRelease.self) { try await app.apply(.stop) }
            try #require(try files.pendingNetworkRelease(id) == pending)
        }

        await peer.interrupt(nil)
        let reopened = try await setup(runtime)
        let accepted = await reopened.handle(self.request(.project(.stop, nil, ["app"])))
        try #require(accepted.code == 0 && accepted.operationID != nil, "\(accepted.stderr)")
        try await #require(throws: Problem.self) { try await peer.manager.perform(.acquire(request)) }
        try #require(try files.pendingNetworkRelease(id) == nil)
        try #require(try await peer.perform(.inspect).leases.isEmpty)
        try #require(await peer.cancellations.count == 1)
        try #require(await runtime.launchRequests == 1)
        try await reopened.shutdown()
        try trial.finish(.passed)
    }

    @Test func journalRejectsStaleCompletion() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/cleanup -> compare owner and exact work on update"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: connected)
        try await app.apply(.stop)
        let id = try #require(try files.load()?.id)
        let entry = try #require(try await runtime.networks.perform(.inspect).registrations[owner])
        let first = NetworkRelease(acquiring: entry)
        let next = NetworkRelease(acquiring: entry)
        let clock = ManualClock()
        func register(_ release: NetworkRelease) throws {
            try files.reserveAcquisition(
                AllocationAdmission(
                    pending: release,
                    target: id,
                    revision: files.allocationRevision(id, matching: nil),
                    timing: .recovery(nil)
                )
            )
        }
        try register(first)
        let receipt = try first.resolve(
            .absent(NetworkSnapshot(instance: InstanceID())),
            owner: owner,
            target: id
        )
        try files.resolveNetworkRelease(receipt)
        try register(next)
        try #require(throws: Problem.self) {
            try files.reserveReturn(.retry(first, for: id, clock: clock))
        }
        let empty = NetworkSnapshot(instance: InstanceID())
        let stale = try first.resolve(.absent(empty), owner: owner, target: id)
        try #require(throws: Problem.self) { try files.resolveNetworkRelease(stale) }
        try #require(throws: OwnershipConflict.self) {
            try next.resolve(.absent(empty), owner: owner, target: ContainerID())
        }
        try #require(try files.pendingNetworkRelease(id) == next)
        let charged = try files.reserveReturn(.retry(next, for: id, clock: clock))
        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        try #require(throws: Problem.self) {
            try reopened.reserveReturn(.retry(next, for: id, clock: clock))
        }
        try #require(try reopened.pendingNetworkRelease(id) == charged)
        try #require(throws: NetworkRetryDeferred.self) {
            try reopened.reserveReturn(.retry(charged, for: id, clock: clock))
        }
        var exhausted = charged
        for _ in 2...3 {
            clock.advance(by: .seconds(10))
            exhausted = try reopened.reserveReturn(.retry(exhausted, for: id, clock: clock))
        }
        try #require(throws: Problem.self) {
            try reopened.reserveReturn(.begin(next, for: id, replacing: exhausted, clock: clock))
        }
        try #require(throws: Problem.self) {
            try reopened.reserveReturn(.retry(exhausted, for: id, clock: clock))
        }
        try #require(try reopened.pendingNetworkRelease(id)?.attempts == 3)
        try trial.finish(.passed)
    }

    @Test func serviceAdmissionDoesNotReserveSkippedChildren() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/restart -> skip before acquisition and preserve independent service"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AcquisitionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let runner = ProjectAdmission(runtime: runtime)
        let dependent = Spec(image: image, command: ["run"], networks: connected.networks, dependsOn: ["db"])
        let specs = ["db": offline, "app": dependent, "worker": connected]
        var members: [String: Controller] = [:]
        for name in specs.keys {
            let files = try ContainerFiles(home: home, project: "demo", service: name)
            members[name] = try Controller(files: files, runtime: runtime)
        }
        _ = try await runner.submit(.up, specs: specs, selected: [], members: members)
        _ = try await runner.submit(.stop, specs: nil, selected: ["app", "worker"], members: members)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        await db.rejectStop(true)
        try await #require(throws: ServiceResults.self) {
            try await runner.submit(.restart, specs: nil, selected: [], members: members)
        }
        try #require(await peer.attempts.map(\.registration.owner.service) == ["worker"])
        try #require(await members["worker"]?.state == .running)
        try #require(try await members["app"]?.pendingRestart() == nil)
        await db.rejectStop(false)
        _ = try await runner.submit(.down, specs: nil, selected: [], members: members)
        try trial.finish(.passed)
    }
}
