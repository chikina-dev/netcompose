import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: ["project", "network", "container"])
    func conflictingInventoryDoesNotBlockUnrelatedProjects(_ conflict: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        func inventory(_ name: String, subnet: String) async throws -> ResourceInventory {
            let file = try ContainerFiles(home: home, project: name, service: owner.service)
            let spec = Spec(
                image: image,
                command: ["run"],
                restart: .always,
                networks: [Attachment(NetworkConfig(name: "lan", subnet: subnet))]
            )
            let pending = try await file.prepare(runtime.resolve(spec), runtime: runtime)
            _ = try file.activatedFixture(pending)
            let workspace = Workspace(project: name, home: home, runtime: runtime, launches: LaunchScope())
            return try await workspace.planRestoration([file])
        }
        let first = try await inventory("one", subnet: "10.30.0.0/24")
        var second = try await inventory("two", subnet: "10.31.0.0/24")
        let third = try await inventory("other", subnet: "10.32.0.0/24")
        switch conflict {
        case "project": second = first
        case "network": second.network?.declaration.id = try #require(first.network?.declaration.id)
        default: second.identities = first.identities
        }
        let result = try await ResourceInventory.reconcile(
            [first, third, second],
            networks: runtime.networks,
            mode: .startup
        )
        #expect(Set(result.conflicts.keys) == Set(["one", second.definition.name]))
        #expect(await runtime.launchOwners == [Owner(project: "other", service: owner.service)])
        let state = try await runtime.networks.perform(.inspect)
        #expect(Set(state.declarations.keys) == ["other"])
        for member in third.ordered { try await member.shutdown() }
    }

    @Test func lostDependencyIndexRebuildsTheSameRestart() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let client = Spec(image: image, command: ["run"], dependsOn: ["db"])
        _ = try await first.workspace(owner.project).run(
            .up,
            specs: [owner.service: client, "db": offline],
            selected: []
        )
        try await first.shutdown()
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try file.load()?.id)
        let change = NetworkChange(project: owner.project, requests: [:])
        let targets = [owner.service: id]
        _ = try file.begin(
            change,
            deleting: [:],
            declaration: nil,
            restarting: targets,
            localTargets: targets
        )
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let wait = try #require(await next.hostRetries.entries[owner])
        try #require(wait.waitingFor == [Owner(project: owner.project, service: "db")])
        await next.forgetHostWait(for: owner)
        _ = await next.review(.container(owner, id))
        let restored = try #require(await next.hostRetries.entries[owner])
        #expect(restored.attempt == wait.attempt)
        #expect(restored.waitingFor == wait.waitingFor)
        #expect(try file.restartIntent(id) == .requested(change.id))
        #expect(await runtime.launchRequests == 2)
        let result = await next.handle(request(.project(.start, nil, ["db"])))
        try #require(result.code == 0)
        let member = try await next.workspace(owner.project).existing(owner.service)
        try await LifecycleRegressionTests().waitFor("restart after rediscovered dependency") {
            await member.state == .running
        }
        #expect(try file.restartIntent(id) == nil)
        #expect(await runtime.launchRequests == 4)
        try await next.shutdown()
    }

    @Test(arguments: [RestartPolicy.no, .always])
    func initialOutageResumesOnlyUnconsumedReasons(_ restart: RestartPolicy) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await setup(runtime)
        let policy = Spec(image: image, command: ["run"], restart: restart, networks: connected.networks)
        _ = try await first.workspace(owner.project).run(
            .up,
            specs: [owner.service: connected, "other": policy],
            selected: []
        )
        try await first.shutdown()
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try file.load()?.id)
        let request = NetworkChange(project: owner.project, requests: [:])
        let targets = [owner.service: id]
        _ = try file.begin(
            request,
            deleting: [:],
            declaration: nil,
            restarting: targets,
            localTargets: targets
        )
        let registration = try #require(try await peer.perform(.inspect).registrations[owner])
        let held = try await peer.perform(.acquire(.init(registration: registration)))
        let binding = NetworkBinding(try #require(held.leases[owner]))
        _ = try await peer.perform(.attach(binding))

        await peer.block(.off)
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        #expect(await next.hostRetries.entries.isEmpty)
        #expect(try file.restartIntent(id) == .requested(request.id))
        #expect(try file.allocationWait(id) == nil)
        await peer.block(nil)
        let other = try await next.workspace(owner.project).existing("other")
        let otherID = try #require(await other.containerID)
        _ = await next.review(.container(other.owner, otherID))
        try await next.waitForHostIdle()
        #expect(await next.hostRetries.entries.isEmpty)
        _ = await next.review(.container(owner, id))
        try await next.waitForHostIdle()
        #expect(try file.restartIntent(id) == nil)
        let expected = restart == .always ? 4 : 3
        #expect(await runtime.launchRequests == expected)
        #expect(await other.state == (restart == .always ? .running : .stopped))
        _ = await next.review(.container(other.owner, otherID))
        _ = await next.review(.container(owner, id))
        try await next.waitForHostIdle()
        #expect(await runtime.launchRequests == expected)
        let state = try await peer.perform(.inspect)
        let active = try #require(state.bindings[owner])
        #expect(active != binding && state.isActive(active))
        try await next.shutdown()
    }

    @Test func durableNoticeDoesNotRequireALiveProject() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let change = NetworkChange(project: owner.project, requests: [:], subnets: ["10.1.0.0/24"])
        var request = try files.begin(change, deleting: [:], declaration: nil)
        _ = try await NetworkCoordinator.prepare(&request, networks: runtime.networks, storage: files)
        try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        try await runtime.networks.perform(.commit(request.id))
        try files.simulateCompletion(request.id)
        try NetworkReservationStore.clear(in: home, project: owner.project)
        let notice = try #require(try files.pendingAcknowledgements().first)
        let key = ReconciliationTarget.networkNotice(notice)
        try #require(try files.membership() == nil)
        try #require(await daemon.discoverWork(.durable).contains(key))
        _ = await daemon.review(key)
        #expect(try files.pendingAcknowledgements().isEmpty)
        #expect(try await runtime.networks.perform(.inspect).receipts[request.id] == nil)
        #expect(await !daemon.discoverWork(.durable).contains(key))
        try await daemon.shutdown()
    }

    @Test func exhaustedCancellationStillObservesLateConfirmationWithoutALease() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await setup(runtime)
        _ = try await old.workspace(owner.project).run(.up, specs: [owner.service: connected], selected: [])
        try await old.shutdown()
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try file.load()?.id)
        let state = try await runtime.networks.perform(.inspect)
        let registration = try #require(state.registrations[owner])
        var exhausted = NetworkRelease(acquiring: registration)
        let clock = ManualClock()
        try file.reserveAcquisition(
            AllocationAdmission(
                pending: exhausted,
                target: id,
                revision: file.allocationRevision(id, matching: nil),
                timing: .recovery(nil)
            )
        )
        for _ in 1...3 {
            exhausted = try file.reserveReturn(.retry(exhausted, for: id, clock: clock))
            clock.advance(by: .seconds(10))
        }
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try file.heldAllocation(id) == nil)
        _ = await next.review(.container(owner, id))
        #expect(try file.pendingNetworkRelease(id) == exhausted)
        let cancellation = try #require(exhausted.acquisition?.cancellation)
        try await runtime.networks.perform(.advance(registration, cancellation))
        _ = await next.review(.container(owner, id))
        #expect(try file.pendingNetworkRelease(id) == nil)
        #expect(await runtime.launchRequests == 1)
        try await next.shutdown()
    }

    @Test func oldBindingCannotBypassExhaustedTransferBudget() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let first = try await setup(runtime, clock: clock)
        let workspace = await first.workspace(owner.project)
        _ = try await workspace.run(.up, specs: [owner.service: connected], selected: [])
        await peer.block(.detach)
        let response = await first.handle(request(.project(.restart, nil, [owner.service])))
        try #require(response.code != 0)
        for delay in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(delay))
            clock.advance(by: .seconds(delay))
        }
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try file.load()?.id)
        try await LifecycleRegressionTests().waitFor("all automatic detaches reserved") {
            try file.pendingNetworkRelease(id)?.attempts == 3
        }
        let member = try await workspace.existing(owner.service)
        try await Controller.withMutations([member]) { _ in () }
        let pending = try #require(try file.pendingNetworkRelease(id))
        let state = try await peer.perform(.inspect)
        let binding = try #require(state.bindings[owner])
        let current = try #require(state.leases[owner])
        try #require(pending.provesRetirement(of: binding, on: current))
        await first.beginShutdown()
        let launches = await first.launches
        try await launches.close().drain().verifyOwner(launches)
        await peer.block(nil)
        let next = Daemon(
            home: home,
            runtime: FakeRuntime(networkService: peer),
            catalog: await first.catalog
        )
        try await next.restore(StartupCleanup.run(in: home))
        _ = await next.review(.container(owner, id))
        #expect(try file.pendingNetworkRelease(id) == pending)
        #expect(try await peer.perform(.inspect).bindings[owner] == binding)
        let stop = await next.handle(request(.project(.stop, nil, [owner.service])))
        #expect(stop.code == 0)
        #expect(try await peer.perform(.inspect).bindings[owner] == nil)
        try await next.shutdown()
    }

    @Test(arguments: [false, true])
    func lostBatchResponseRetainsTheOriginalDeadline(delayed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace(owner.project).run(.up, specs: [owner.service: spec], selected: [])
        try await old.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.block(delayed ? .restoreLate : .restoreLost)
        try await next.restore(StartupCleanup.run(in: home))
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let id = try #require(try file.load()?.id)
        let wait = try #require(try file.allocationWait(id))
        let initial = try #require(await next.hostRetries.entries[owner])
        #expect(initial.deadline == clock.now + .seconds(90))
        #expect(wait.until == clock.wallNow.addingTimeInterval(90))
        #expect(try file.pendingNetworkRelease(id) == nil)
        #expect(try await peer.perform(.inspect).leases[owner] == nil)
        if delayed {
            let late = try await peer.deliver()
            #expect(late.issues[owner] != nil)
        }

        // Lose both the queue notification and the deadline index. The
        // durable scan must not create a new reason or postpone the old one.
        await next.forgetHostWait(for: owner)
        let lost = await next.handle(request(.health))
        #expect(lost.stdout.contains("app: network retry"), "\(lost.stdout)")
        #expect(lost.stdout.contains(id.description))
        #expect(try ServiceHome(home).hasPendingWork())
        clock.advance(by: .seconds(52))
        let target = ReconciliationTarget.container(owner, id)
        try #require(await next.discoverWork(.durable).contains(target))
        _ = await next.review(target)
        let restored = try #require(await next.hostRetries.entries[owner])
        #expect(restored.attempt == initial.attempt)
        #expect(restored.deadline == initial.deadline)
        try await clock.waitForAlarm(in: .seconds(38))
        clock.advance(by: .seconds(37))
        #expect(await runtime.launchRequests == 1)
        #expect(await peer.requests == 1)
        clock.advance(by: .seconds(1))
        try await next.waitForHostIdle()
        #expect(await runtime.launchRequests == 2)
        #expect(await peer.requests == 2)
        #expect(try file.allocationWait(id) == nil)
        #expect(try file.heldAllocation(id) != nil)
        try await next.shutdown()
    }

    @Test func registrationsRequireAllRequestedInterfaces() throws {
        let lan = Attachment(NetworkConfig(name: "lan"), ip: "10.2.0.2")
        let wan = Attachment(NetworkConfig(name: "wan"), mac: "02:aa:00:00:00:03")
        let registration = NetworkRegistration(
            owner: owner,
            identity: .container(ProjectID(), ContainerID()),
            requests: [lan, wan],
            instance: InstanceID()
        )
        func accepts(_ links: [Link]) -> Bool {
            var lease = Lease(
                instance: registration.instance,
                owner: owner,
                links: links,
                requests: registration.requests
            )
            lease.registration = registration
            return registration.accepts(lease)
        }
        func interface(_ network: String, _ index: Int, address: String, mac: String) -> Link {
            Link(
                generation: Generation(),
                network: network,
                guest: "eth\(index)",
                ip: address,
                mac: mac,
                gateway: "10.2.0.1",
                prefix: 24
            )
        }
        let first = interface("lan", 0, address: "10.2.0.2", mac: "02:aa:00:00:00:02")
        let second = interface("wan", 1, address: "10.3.0.2", mac: "02:AA:00:00:00:03")
        #expect(accepts([first, second]))
        #expect(!accepts([first]))
        #expect(!accepts([first, first]))
        #expect(!accepts([second, first]))
        #expect(!accepts([interface("lan", 0, address: "10.2.0.4", mac: first.mac), second]))
        #expect(!accepts([first, interface("wan", 1, address: second.ip, mac: first.mac)]))
    }
}

extension Daemon {
    fileprivate func forgetHostWait(for owner: Owner) async {
        hostRetries.cancel(owner)
        hostWork = .idle
        await scheduler().replace(.home, at: nil)
    }
}
