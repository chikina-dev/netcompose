import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Synchronization
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private final class ObservedSegment: NetworkSegment {
    let subnet: String
    init(_ subnet: String) { self.subnet = subnet }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func restorationSeparatesReservationsFromHostAcquisitions(startPeers: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/restoreDemand/peers=\(startPeers) -> open only shared active networks"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let previous = try await setup(FakeRuntime())
        let unused = NetworkConfig(name: "unused", subnet: "10.73.0.0/24")
        let fixed = Spec(
            image: image,
            command: ["run"],
            networks: [Attachment(lan, ip: "10.72.0.2"), Attachment(unused)]
        )
        let policy: RestartPolicy = startPeers ? .always : .no
        let peer = Spec(image: image, command: ["run"], restart: policy, networks: [Attachment(lan)])
        _ = try await previous.workspace(owner.project).run(
            .up,
            specs: ["fixed": fixed, "a": peer, "b": peer],
            selected: []
        )
        try await previous.shutdown()

        let opened = Mutex([String]())
        let manager = NetworkManager { config in
            opened.withLock { $0.append(config.name) }
            guard let subnet = config.subnet else { throw Problem("Unexpected automatic subnet") }
            return ObservedSegment(subnet)
        }
        let runtime = FakeRuntime(networkService: manager)
        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        for _ in 1...2 {
            let status = await daemon.handle(request(.health))
            try #require(!status.stdout.contains("Blocked"))
            let services = await daemon.handle(request(.status))
            try #require(services.stdout.contains("fixed\tstopped"))
        }

        let calls = opened.withLock { $0 }
        try #require(calls == (startPeers ? ["lan"] : []))
        let state = try await manager.perform(.inspect)
        try #require(state.leases.count == (startPeers ? 2 : 0))
        try #require(state.leases.values.allSatisfy { $0.links.first?.ip != "10.72.0.2" })
        try #require(await runtime.launches == (startPeers ? 2 : 0))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func failedReplacementReleasesTheStoppedGuestsNetwork() async throws {
        let trial = try Evidence.Trial(["boundary/executed/failedReplacement -> release before returning"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": connected, "peer": connected], selected: [])
        let previous = try await runtime.networks.perform(.inspect)
        let peer = try #require(previous.bindings[Owner(project: "demo", service: "peer")])
        await runtime.rejectLaunch(true)
        let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try #require(result.code == 1)

        let stopped = try await runtime.networks.perform(.inspect)
        try #require(stopped.leases[owner] == nil && stopped.bindings[owner] == nil)
        try #require(stopped.isActive(peer))
        try #require(try await workspace.existing("app").state == .stopped)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func disjointStartSurvivesDeclarationDecision(commit: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/prepareAndStart/commit=\(commit) -> preserve independent lease"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        _ = try await workspace.run(.stop, selected: ["app"])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let definition = try files.networkDefinition()
        let peer = Owner(project: "demo", service: "peer")
        let requested = Attachment(lan, ip: "10.72.0.2")
        var change = NetworkChange(project: "demo", requests: [peer: [requested]])
        change.base = definition.declaration.revision
        change.desired = definition.declaration
        change.desired?.connections["peer"] = [requested]
        change.desired?.containers?["peer"] = ContainerID()
        change.desired?.revision += 1
        let prepared = try await runtime.networks.perform(.prepare(change))
        try #require(prepared.leases[peer]?.links.first?.ip == requested.ip)
        let provisional = try #require(prepared.leases[peer]?.registration)
        try #require(provisional.transaction == change.id)
        try await #require(throws: Problem.self) {
            try await runtime.networks.perform(.acquire(NetworkAcquisition(registration: provisional)))
        }

        _ = try await workspace.run(.start, selected: ["app"])
        let live = try await runtime.networks.perform(.inspect)
        let binding = try #require(live.bindings[owner])
        try #require(binding.lease.links.first?.ip != requested.ip)
        try #require(live.declarations[owner.project]?.revision == change.base)
        try #require(live.transactions.count == 1)

        try await runtime.networks.perform(commit ? .commit(change.id) : .abort(change.id))
        let after = try await runtime.networks.perform(.inspect)
        try #require(after.isActive(binding))
        try #require((after.leases[peer] != nil) == commit)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func declarationWaitSharesOneDeadline(expire: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/declarationWait/expire=\(expire) -> share 30s deadline"
        ])
        let clock = ManualClock()
        let networks = FakeRuntime().networks
        let events = DeclarationEvents()
        let first = NetworkChange(project: "one", requests: [:])
        let second = NetworkChange(project: "two", requests: [:])
        try await networks.perform(.prepare(first))
        try await networks.perform(.prepare(second))

        let task = Task {
            var waiting = DeclarationWait(
                events: events,
                window: AllocationWindow(clock: clock, command: nil)
            )
            try await waiting.resolve(first.id, networks: networks)
            try await waiting.resolve(second.id, networks: networks)
        }
        defer { task.cancel() }

        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(22))
        try await networks.perform(.commit(first.id))
        events.resolved(first.id)
        try await clock.waitForAlarm(in: .seconds(8))

        clock.advance(by: .seconds(expire ? 8 : 7))
        try await networks.perform(.abort(second.id))
        events.resolved(second.id)
        if expire {
            try await #require(throws: Problem.self) { try await task.value }
        } else {
            try await task.value
        }
        try trial.finish(.passed)
    }


    @Test func stopCancelsAStartWaitingForAProvisionalAddress() async throws {
        let trial = try Evidence.Trial(["boundary/executed/stopWhileWaiting -> no launch on late resolution"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        let network = NetworkConfig(name: "tiny", subnet: "10.71.0.0/30")
        let app = Spec(image: image, command: ["run"], networks: [Attachment(network)])
        _ = try await workspace.run(.up, specs: ["app": app], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        var declaration = try file.networkDefinition().declaration
        let peer = Owner(project: owner.project, service: "worker")
        var pending = NetworkChange(project: owner.project, requests: [peer: [Attachment(network)]])
        declaration.containers?[peer.service] = ContainerID()
        declaration.connections[peer.service] = pending.requests[peer]
        pending.desired = declaration
        try await runtime.networks.perform(.prepare(pending))

        let start = Task { await daemon.handle(request(.project(.start, nil, ["app"]))) }
        defer { start.cancel() }
        try await clock.waitForAlarm(in: .seconds(30))
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 0)
        try #require(await start.value.code == 1)
        try await runtime.networks.perform(.abort(pending.id))
        let controller = try await workspace.existing("app")
        controller.launches.declarations.resolved(pending.id)
        clock.advance(by: .seconds(60))
        try #require(await runtime.launchRequests == 1)
        try #require(await controller.state == .stopped)
        try #require(try await runtime.networks.perform(.inspect).leases.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func aProvisionalReservationCanBlockOnlyOneOfSeveralInterfaces() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/sharedPool -> no partial allocation while waiting"
        ])
        let networks = FakeRuntime().networks
        let scarce = NetworkConfig(name: "scarce", subnet: "10.7.0.0/30")
        let peer = Owner(project: owner.project, service: "worker")
        var declaration = Declaration()
        declaration.containers = [owner.service: ContainerID()]
        declaration.connections[owner.service] = [Attachment(lan), Attachment(scarce)]
        let input = NetworkDefinition(
            project: owner.project,
            declaration: declaration,
            reservations: NetworkReservations()
        )
        let state = try await networks.perform(.define(input))
        let registration = try #require(state.registrations[owner])
        var pending = NetworkChange(
            project: owner.project,
            requests: [peer: [Attachment(scarce, ip: "10.7.0.2")]]
        )
        declaration.containers?[peer.service] = ContainerID()
        declaration.connections[peer.service] = pending.requests[peer]
        pending.desired = declaration
        try await networks.perform(.prepare(pending))

        let request = NetworkAcquisition(registration: registration)
        let blocked = try await networks.perform(.acquire(request))
        try #require(blocked.conflicts[owner] == pending.id)
        try #require(try await networks.perform(.inspect).leases[owner] == nil)

        try await networks.perform(.abort(pending.id))
        let available = try await networks.perform(.acquire(request))
        try #require(available.leases[owner]?.links.count == 2)
        try trial.finish(.passed)
    }


    @Test func handoffRequiresTheRetiringBindingAndFencesLateCommands() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/retireBinding -> one transfer, old release rejected"
        ])
        let networks = FakeRuntime().networks
        let builder = BuilderID()
        let allocated = try await networks.registerBuilder(builder, link: Attachment(lan))
        let entry = try #require(allocated.registration)
        let binding = NetworkBinding(allocated)
        try await networks.perform(.attach(binding))
        try await networks.perform(.activate(binding))

        let operation = UUID()
        let transfer = NetworkCommand.advance(entry, operation, retiring: binding)
        try await networks.perform(transfer)
        let repeatResult = try await networks.perform(transfer)
        let held = try #require(repeatResult.leases[.builder])
        try #require(held.id == allocated.id && held.registration?.transfer == operation)
        try #require(held.registration?.generation != entry.generation)
        try await #require(throws: Problem.self) {
            try await networks.perform(.advance(entry, UUID(), retiring: binding))
        }
        try await #require(throws: Problem.self) { try await networks.perform(.release(held)) }
        try await networks.perform(.detach(binding))
        try await networks.perform(.release(allocated))
        try #require(try await networks.perform(.inspect).leases[.builder] == held)
        try await networks.unregisterBuilder(builder)
        try trial.finish(.passed)
    }


    @Test func builderReorderingCannotResurrectRetiredOwners() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/builderOrder -> no resurrection or project transaction"
        ])
        let manager = FakeRuntime().networks
        let state = try await manager.perform(.inspect)
        let register = try BuilderRegistration(
            .register,
            id: BuilderID(),
            link: Attachment(lan),
            after: state
        )
        let cancel = try register.cancellation()
        try await manager.perform(.builder(cancel))
        try await #require(throws: Problem.self) { try await manager.perform(.builder(register)) }

        let next = BuilderID()
        let lease = try await manager.registerBuilder(next, link: Attachment(lan))
        try await #require(throws: Problem.self) { try await manager.perform(.builder(cancel)) }
        let current = try await manager.perform(.inspect)
        try #require(current.leases[.builder] == lease)
        try #require(current.registrations[.builder]?.identity == .builder(next))
        try #require(current.declarations.isEmpty)
        try #require(current.transactions.isEmpty)
        try await manager.unregisterBuilder(next)
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func concurrentStartProtectsLeaseBeforePrepare() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/leaseBeforePrepare"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InFlightNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        let dynamic = fixture.connected
        _ = try await project.run(.up, specs: ["b": dynamic], selected: [])
        let owner = Owner(project: "demo", service: "b")
        let first = try #require(try await peer.snapshot().leases[owner]?.links.first)
        _ = try await project.run(.stop, selected: ["b"])
        let fixed = Spec(
            image: fixture.image,
            command: ["run"],
            networks: [Attachment(fixture.lan, ip: first.ip)]
        )
        let specs = ["a": dynamic, "b": dynamic, "c": fixed]
        let hold = try #require(
            ShutdownScenario.required.first {
                $0.boundary == .prepare && $0.pause == .before && !$0.loseReply
            }
        )
        await peer.arm(hold)
        let pending = Task { await daemon.handle(fixture.request(.project(.up, specs, ["a"]))) }
        do {
            try await peer.waitUntilHeld()
            try await send(.project(.start, nil, ["b"]), to: daemon)
            try #require(try await peer.snapshot().leases[owner]?.links.first?.ip == first.ip)
        } catch {
            await peer.deliver()
            _ = await pending.value
            throw error
        }
        await peer.deliver()
        try #require(await pending.value.code != 0)
        let live = try await peer.snapshot()
        try #require(live.leases[owner]?.links.first?.ip == first.ip)
        try #require(live.transactions.isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func disksPrepareWhileNetworkIsPending(lostReply: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/parallelPreparation/lost=\(lostReply)"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InFlightNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        let hold = try #require(
            ShutdownScenario.required.first {
                $0.boundary == .prepare && $0.pause == .before && $0.loseReply == lostReply
            }
        )
        await peer.arm(hold)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            networks: fixture.connected.networks,
            dependsOn: ["db"]
        )
        let launch = fixture.request(.project(.up, ["app": spec, "db": fixture.connected], ["app"]))
        let pending = Task { await daemon.handle(launch) }
        let file = try app
        do {
            try await peer.waitUntilHeld()
            try await waitFor("both staged disks while network preparation is blocked") {
                try file.db.read { rows in
                    let staged = try rows.keys(StagedDisk.namespace)
                    return try staged.count == 2
                        && staged.allSatisfy { name in
                            let key = Key<StagedDisk>(StagedDisk.namespace, name)
                            return try rows.get(key)?.configuration != nil
                        }
                }
            }
            try #require(await runtime.launchRequests == 0)
            try await waitFor("image claim returned before network reply") { await !daemon.isBusy(.images) }
            try #require(try file.db.read { try $0.keys(file.index.namespace).isEmpty })
            try #require(try LocalStorage(home: home).savedImages() == [fixture.image])
        } catch {
            await peer.deliver()
            _ = await pending.value
            throw error
        }

        await peer.deliver()
        let result = await pending.value
        try #require((result.code == 0) == !lostReply, "\(result.stderr)")
        try #require(try file.db.read { try $0.keys(StagedDisk.namespace).isEmpty })
        try #require(await runtime.launchRequests == (lostReply ? 0 : 2))
        let protected = try LocalStorage(home: home).savedImages()
        try #require(protected == (lostReply ? [] : [fixture.image]))
        if lostReply {
            try #require(try file.pendingOperations().isEmpty)
            try #require(try await peer.snapshot().leases.isEmpty)
            try #require(try FileManager.default.contentsOfDirectory(atPath: file.root.path).isEmpty)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func missingOrEarlyDeclarationNoticeDoesNotSettleTheWait() async throws {
        let trial = try Evidence.Trial(["boundary/executed/declarationWait/rediscovery"])
        let clock = ManualClock()
        let networks = FakeRuntime().networks
        let events = DeclarationEvents()
        let change = NetworkChange(project: "lost", requests: [:])
        try await networks.perform(.prepare(change))
        let task = Task {
            var wait = DeclarationWait(events: events, window: AllocationWindow(clock: clock, command: nil))
            try await wait.resolve(change.id, networks: networks)
        }
        defer { task.cancel() }
        try await clock.waitForAlarm(in: .seconds(1))
        events.resolved(change.id)
        clock.advance(by: .seconds(1))
        try await clock.waitForAlarm(in: .seconds(29))
        try await networks.perform(.abort(change.id))
        clock.advance(by: .seconds(1))
        try await task.value
        try #require(clock.pending == 0)
        try trial.finish(.passed)
    }
}
