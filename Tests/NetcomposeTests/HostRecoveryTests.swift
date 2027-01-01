import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor HostRecoveryPeer: NetworkService {
    let networks = FakeRuntime().networks
    enum Mode { case healthy, busy, offline, advance, inspect, definition }
    var mode = Mode.healthy
    private(set) var lostDefinitions = 0
    private(set) var handoffs = 0
    private var checkHandoff: (@Sendable () throws -> Void)?
    func beforeHandoff(_ check: (@Sendable () throws -> Void)?) { checkHandoff = check }
    private var definitionGate: (@Sendable () async -> Void)?
    func pauseDefinition(_ gate: @escaping @Sendable () async -> Void) { definitionGate = gate }
    private var observeDetach: (@Sendable (NetworkBinding) async throws -> Void)?
    private(set) var verifiedDetaches = 0
    func beforeDetach(_ observe: @escaping @Sendable (NetworkBinding) async throws -> Void) {
        observeDetach = observe
    }
    func set(_ mode: Mode) { self.mode = mode }
    func perform(_ cmd: NetworkCommand) async throws -> NetworkSnapshot {
        if case .handoff = cmd {
            handoffs += 1
            try checkHandoff?()
        }
        if case .define = cmd, let gate = definitionGate {
            definitionGate = nil
            await gate()
        }
        switch (cmd, mode) {
        case (.define, .definition):
            _ = try await networks.perform(cmd)
            lostDefinitions += 1
            throw Problem("definition response lost")
        case (_, .offline): throw Problem("offline")
        case (.restore(let items), .busy) where !items.isEmpty: throw HostUnavailable("fixed subnet busy")
        case (.acquire, .busy), (.prepare, .busy): throw Problem("host busy")
        case (.advance, .advance):
            _ = try await networks.perform(cmd)
            mode = .inspect
            throw Problem("advance response lost")
        case (.inspect, .inspect):
            mode = .healthy
            throw Problem("inspect response lost")
        case (.detach(let binding), _) where observeDetach != nil:
            try await observeDetach?(binding)
            verifiedDetaches += 1
            return try await networks.perform(cmd)
        default: return try await networks.perform(cmd)
        }
    }
}

extension LifecycleRegressionTests {
    @Test func restartWaitUsesOnlyItsOwnResources() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/independentWakeup"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let old = try await fixture.setup(runtime, clock: clock)
        let app = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let remote = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        _ = try await old.workspace("other").run(.up, specs: ["server": remote], selected: [])
        _ = try await old.workspace("demo").run(
            .up,
            specs: ["db": fixture.offline, "app": app],
            selected: []
        )
        let guest = try #require(await runtime.guests[fixture.owner])
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let member = try await old.workspace("demo").existing("db")
        await guest.pauseBeforeStop {
            await db.exit(0)
            try await LifecycleRegressionTests().waitFor("db exit") { await member.state == .exited }
        }
        let pending = await old.handle(fixture.request(.project(.restart, nil, ["app"])))
        let id = try #require(pending.operationID)
        try #require(pending.code == 2)
        try await old.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        let held = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await peer.pauseDefinition {
            held.continuation.finish()
            for await _ in resume.stream {}
        }
        let boot = Task { try await next.restore(StartupCleanup.run(in: home)) }
        for await _ in held.stream {}
        try await waitFor("waiting for db") { await next.hostRetries.owners.contains(fixture.owner) }
        try await send(.project(.start, nil, ["db"]), to: next)
        let store = LocalStorage(home: home)
        clock.advance(by: .seconds(300))
        _ = await next.review(.home)
        try await waitFor("original restart") { try store.result(id)?.code == 0 }
        try #require(await runtime.launchOwners.filter { $0 == fixture.owner }.count == 2)
        resume.continuation.finish()
        try await boot.value
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func localRestorationProgressesWhileAColdDetachIsPending(mixed: Bool) async throws {
        let rule = mixed ? "independentDetachMember" : "independentDetach"
        let trial = try Evidence.Trial(["boundary/executed/convergence/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let local = Spec(image: fixture.image, command: ["run"], restart: .always)
        let name = mixed ? "demo" : "other"
        var specs = ["app": fixture.connected]
        if mixed {
            specs["local"] = local
        } else {
            _ = try await first.workspace(name).run(.up, specs: ["local": local], selected: [])
        }
        _ = try await first.workspace("demo").run(.up, specs: specs, selected: [])
        try await first.shutdown()

        let owner = fixture.owner
        let registration = try #require(try await peer.perform(.inspect).registrations[owner])
        let held = try await peer.perform(.acquire(.init(registration: registration)))
        let binding = NetworkBinding(try #require(held.leases[owner]))
        _ = try await peer.perform(.attach(binding))
        _ = try await peer.perform(.activate(binding))
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        await peer.beforeDetach { observed in
            try #require(observed == binding)
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        let boot = Task { try await next.restore(StartupCleanup.run(in: home)) }
        defer { resume.continuation.finish() }
        for await _ in entered.stream {}
        try await waitFor("local launch before detach") {
            try await next.workspace(name).existing("local").state == .running
        }
        try #require(await runtime.launchRequests == 3)
        resume.continuation.finish()
        try await boot.value
        try #require(await peer.verifiedDetaches == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func localRestorationDoesNotWaitForAnotherPoolsDefinition(mixed: Bool) async throws {
        let rule = mixed ? "independentMember" : "independentPool"
        let trial = try Evidence.Trial(["boundary/executed/convergence/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let local = Spec(image: fixture.image, command: ["run"], restart: .always)
        let remote = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        var specs = ["app": local]
        if mixed {
            let lan = NetworkConfig(name: "other", subnet: "10.74.0.0/24")
            specs["idle"] = Spec(image: fixture.image, command: ["run"], networks: [Attachment(lan)])
        }
        _ = try await first.workspace("demo").run(.up, specs: specs, selected: [])
        let project = mixed ? "aaa" : "other"
        _ = try await first.workspace(project).run(.up, specs: ["server": remote], selected: [])
        try await first.shutdown()

        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        await peer.pauseDefinition {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        let boot = Task { try await daemon.restore(StartupCleanup.run(in: home)) }
        defer { resume.continuation.finish() }
        for await _ in entered.stream {}
        try await waitFor("independent project") {
            try await daemon.workspace("demo").existing("app").state == .running
        }
        let status = await daemon.handle(fixture.request(.status))
        try #require(status.code == 0 && status.stdout.contains("running"))
        try #require(await runtime.launchRequests == (mixed ? 4 : 3))
        resume.continuation.finish()
        try await boot.value
        try #require(await runtime.launchRequests == (mixed ? 5 : 4))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true]) func stopObservationSurvivesScans(explicit: Bool) async throws {
        let trial = try Evidence.Trial([
            explicit
                ? "boundary/executed/convergence/stopObservation"
                : "boundary/executed/convergence/inactiveObservation"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        try await first.shutdown()

        // Only the surviving network service has evidence of this attachment.
        let owner = fixture.owner
        let registration = try #require(try await peer.perform(.inspect).registrations[owner])
        let held = try await peer.perform(.acquire(.init(registration: registration)))
        let binding = NetworkBinding(try #require(held.leases[owner]))
        _ = try await peer.perform(.attach(binding))
        _ = try await peer.perform(.activate(binding))
        let file = try app
        let id = try #require(try file.load()?.id)
        try #require(try file.heldAllocation(id) == nil)
        let key = ReconciliationTarget.container(owner, id)
        let store = LocalStorage(home: home)
        let clock = ManualClock(deliverAlarms: false)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        let heldDeadline = clock.wallNow.addingTimeInterval(90)
        if !explicit {
            try file.db.update { rows in
                var intent = try #require(try rows.get(file.index))
                intent.allocationPrerequisite = heldDeadline
                try rows.put(file.index, intent)
            }
        }
        await peer.set(.offline)
        try await next.restore(StartupCleanup.run(in: home))
        if !explicit {
            try #require(try file.allocationWait(id)?.until == heldDeadline)
            try #require(await next.discoverWork(.memory).contains(key))
            _ = await next.review(key)
            try #require(try await peer.networks.perform(.inspect).isActive(binding))
            await peer.set(.healthy)
            _ = await next.review(key)
            clock.advance(by: .seconds(1))
            _ = await next.review(key)
            let observed = try await peer.perform(.inspect)
            try #require(observed.bindings[owner] == nil && observed.leases[owner] == nil)
            try #require(await runtime.launchRequests == 1)
            try #require(try file.load()?.manuallyStopped == false)
            try #require(try file.pendingNetworkRelease(id) == nil)
            try #require(try file.allocationWait(id) == nil)
            try await next.shutdown()
            try trial.finish(.passed)
            return
        }
        let stop = await next.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2, "\(stop)")
        let request = try #require(stop.operationID)
        try #require(await next.discoverWork(.memory).contains(key))
        _ = await next.review(key)
        try #require(try store.result(request)?.outcomes == ["app": .pending])
        try #require(try file.interruptedStops() == [id])
        try await next.shutdown()

        let reopened = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await reopened.restore(StartupCleanup.run(in: home))
        try #require(await reopened.discoverWork(.durable).contains(key))
        _ = await reopened.review(key)
        try #require(try store.result(request)?.code == 2)
        try #require(try await peer.networks.perform(.inspect).isActive(binding))

        await peer.set(.healthy)
        _ = await reopened.review(key)
        clock.advance(by: .seconds(1))
        _ = await reopened.review(key)
        let current = try await peer.perform(.inspect)
        try #require(current.leases[owner] == nil && current.bindings[owner] == nil)
        try #require(try file.interruptedStops().isEmpty)
        try #require(try store.result(request)?.code == 0)
        try #require(try store.result(request)?.outcomes == ["app": .achieved])
        try await reopened.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopObservationCannotDetachBeforeAcceptance() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        try await first.shutdown()
        let owner = fixture.owner
        let registration = try #require(try await peer.perform(.inspect).registrations[owner])
        let held = try await peer.perform(.acquire(.init(registration: registration)))
        let binding = NetworkBinding(try #require(held.leases[owner]))
        _ = try await peer.perform(.attach(binding))
        _ = try await peer.perform(.activate(binding))
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        await peer.set(.offline)
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        let files = try app
        let queue = member.launches.resources
        await peer.set(.healthy)
        await peer.beforeDetach { observed in
            try #require(observed == binding)
            let record = try #require(try files.load())
            try #require(record.manuallyStopped)
            let group = try #require(try files.pendingStop(for: record))
            try #require(await queue.version(of: .stop(group, member.identity)) != nil)
            try #require(await queue.version(of: .attachment(owner, binding.id)) != nil)
            try #require(await queue.version(of: .networkSession) == nil)
            try #require(await !member.hasGuest)
        }
        let result = try await send(.project(.stop, nil, ["app"]), to: next)
        try #require(result.operationID != nil)
        try #require(await peer.verifiedDetaches == 1)
        try #require(try await peer.perform(.inspect).leases.isEmpty)
        try #require(try files.interruptedStops().isEmpty)
        try await next.shutdown()
    }

    @Test func queuedAttachmentCannotDetachAReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await daemon.shutdown()
        let files = try app
        let record = try #require(try files.load())
        let owner = fixture.owner
        let registration = try #require(try await peer.perform(.inspect).registrations[owner])
        let state = try await peer.perform(.acquire(.init(registration: registration)))
        let lease = try #require(state.leases[owner])
        let previous = NetworkBinding(lease)
        let next = NetworkBinding(lease)
        _ = try await peer.perform(.attach(previous))
        let observed = try await peer.perform(.activate(previous))
        _ = try await peer.perform(.detach(previous))
        _ = try await peer.perform(.attach(next))
        _ = try await peer.perform(.activate(next))

        let allocation = NetworkCoordinator(runtime: runtime)
        let queue = ResourceQueue()
        try await #require(throws: OwnershipConflict.self) {
            try await allocation.reconcileAttachment(
                previous,
                for: owner,
                record: record,
                storage: files,
                epoch: NetworkEpoch(observed),
                on: queue
            )
        }
        let current = try await peer.perform(.inspect)
        try #require(current.bindings[owner] == next)
        try #require(
            try await allocation.reconcileAttachment(
                next,
                for: owner,
                record: record,
                storage: files,
                epoch: NetworkEpoch(current),
                on: queue
            )
        )
        try #require(try await peer.perform(.inspect).bindings[owner] == nil)
    }

    @Test func queuedReviewRefusesAChangedDecisionSet() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let files = try app
        let workspace = await daemon.workspace("demo")
        let operations = try files.outstandingOperations()
        try #require(operations.isEmpty)
        let tx = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil
        )
        try await #require(throws: Problem.self) {
            try await workspace.reconcile(nil, operations: operations)
        }
        try #require(try files.pendingOperation()?.change.id == tx.id)
        try await workspace.reconcile(nil, operations: files.outstandingOperations())
        try #require(try files.pendingOperation() == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
    }

    @Test(arguments: [false, true])
    func unavailablePeerCannotBypassShutdownBudget(inherited: Bool) async throws {
        let rule = inherited ? "inheritedAfterExhaustion" : "exhaustedShutdown"
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let local = Spec(image: fixture.image, command: ["run"], restart: .always)
        _ = try await first.workspace("demo").run(.up, specs: ["app": local], selected: [])
        try await first.shutdown()
        let handoff = ShutdownHandoff(home: home)
        if inherited {
            _ = try app.begin(NetworkChange(project: "demo", requests: [:]), deleting: [:], declaration: nil)
        }
        try handoff.record(.guests)
        for _ in 0..<3 { try handoff.beginAutomaticRecovery() }

        await peer.set(.offline)
        let clock = ManualClock(deliverAlarms: false)
        let baseline = await peer.handoffs
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 1)
        let offline = await next.handle(fixture.request(.health))
        try #require(offline.stdout.contains("pending operations unknown"))
        await peer.set(.healthy)
        if inherited {
            for target in await next.discoverWork(.durable) { _ = await next.review(target) }
            let tx = try #require(try app.pendingOperation()?.change.id)
            let scheduled = try #require(await next.confirmations[tx])
            clock.advance(by: clock.now.duration(to: scheduled.deadline))
            _ = await next.review(scheduled.target)
            try #require(try app.pendingOperation()?.change.id == tx)
        }
        try #require(await peer.handoffs == baseline)
        let status = await next.handle(fixture.request(.health))
        try #require(status.stdout.contains("Pending shutdown"))
        try #require(!status.stdout.contains("pending operations 0,"))
        try #require(try handoff.pending() == .guests)
        try #require(await runtime.launchRequests == 1)
        try? await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func localRestorationUsesOneHandoffAttempt(reopen: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/localHandoff/\(reopen)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let initial = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(initial)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec, "side": spec], selected: [])
        try await first.shutdown()
        let handoff = ShutdownHandoff(home: home)
        try handoff.record(.guests)
        for _ in 0..<2 { try handoff.beginAutomaticRecovery() }
        let before = try #require(try handoff.current())

        await peer.set(.offline)
        let guests = FakeRuntime(networkService: peer)
        let daemon = Daemon(
            home: home,
            runtime: guests,
            catalog: await first.catalog,
            clock: ManualClock(deliverAlarms: false)
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        let issued = try #require(try handoff.current())
        try #require(issued.target.revision == before.target.revision && issued.target.attempt == 3)
        try #require(await daemon.startupAuthority == issued.target)
        try #require(await guests.launchRequests == 2)
        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        try #require(try handoff.current() == issued)

        if reopen {
            // Simulate loss of the issuing daemon with a new runtime, without a clean handoff.
            let replacement = FakeRuntime(networkService: peer)
            let next = Daemon(home: home, runtime: replacement, catalog: await first.catalog)
            try await next.restore(StartupCleanup.run(in: home))
            try #require(await replacement.launchRequests == 0)
            try #require(try handoff.current() == issued)
            try? await next.shutdown()
        } else {
            await peer.set(.healthy)
            _ = await daemon.review(.shutdownReview(issued.target.revision, issued.target.attempt))
            _ = await daemon.review(.home)
            try #require(try handoff.current() == nil)
            try #require(await guests.launchRequests == 2)
            try await daemon.shutdown()
        }
        try trial.finish(.passed)
    }

    @Test func delayedHandoffMustHaveAReservationBeforeSending() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/lateSession"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        _ = try await first.workspace("demo").run(.up, specs: ["app": fixture.offline], selected: [])
        try await first.shutdown()
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        for _ in 0..<2 { try journal.beginAutomaticRecovery() }
        let initial = try #require(try journal.current())
        let baseline = await peer.handoffs

        await peer.set(.inspect)
        let next = Daemon(
            home: home,
            runtime: runtime,
            catalog: await first.catalog,
            clock: ManualClock(deliverAlarms: false)
        )
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try journal.current() == initial)
        let wake = ReconciliationTarget.shutdownReview(initial.target.revision, initial.target.attempt)
        await peer.beforeHandoff {
            let owner = try #require(try journal.current())
            try #require(owner.target.revision == initial.target.revision && owner.target.attempt == 3)
            throw Problem("Lost session reply")
        }
        _ = await next.review(wake)
        let reserved = try #require(try journal.current())
        try #require(reserved.target.attempt == 3)
        try #require(await peer.handoffs == baseline + 1)
        _ = await next.review(wake)
        try #require(await peer.handoffs == baseline + 1)

        await peer.beforeHandoff(nil)
        _ = await next.review(.shutdownReview(reserved.target.revision, reserved.target.attempt))
        _ = await next.review(.home)
        try #require(try journal.current() == nil)
        try #require(await runtime.launchRequests == 1)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func stopReopensOnlyItsOriginalUnregisteredTargets(connected: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/coldStop/\(connected)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: connected ? fixture.connected.networks : []
        )
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec, "side": spec], selected: [])
        try await first.shutdown()

        let journal = ShutdownHandoff(home: home)
        try journal.record(.guests)
        for _ in 0..<3 { try journal.beginAutomaticRecovery() }
        let saved = try #require(try journal.current())
        let side = try ContainerFiles(home: home, project: "demo", service: "side")
        let previous = try side.load()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let result = await next.handle(fixture.request(.project(.stop, nil, ["app"])))
        let id = try #require(result.operationID)
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .achieved])
        try #require(try app.load()?.manuallyStopped == true)
        try #require(try side.load() == previous)
        try #require(try journal.current() == saved)
        try #require(await runtime.launchRequests == 2)
        try? await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func periodicScanFindsRemotePrepareAfterLostInspection() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/remoteInventory"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await fixture.setup(runtime)
        let change = NetworkChange(project: "demo", requests: [fixture.owner: fixture.connected.networks])
        _ = try await peer.perform(.prepare(change))
        await old.beginShutdown()
        let clock = ManualClock()
        await peer.set(.inspect)
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(try await peer.perform(.inspect).transactions[change.id] == "demo")
        await next.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(300))
        try await waitFor("unowned network preparation reconciled") {
            let snapshot = try await peer.perform(.inspect)
            return snapshot.transactions[change.id] == nil && snapshot.receipts[change.id] == nil
        }
        try #require(await runtime.launchRequests == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func periodicScanRestoresPolicyAfterLostInitialInspection() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await fixture.setup(runtime)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: old)
        let files = try app
        let id = try #require(try files.load()?.id)
        try await old.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.inspect)
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        try #require(await next.needsNetworkReset)
        try #require(await member.needsNetworkObservation)
        try #require(try files.db.read { try $0.get(files.index)?.allocationAttempts } == nil)
        try #require(await runtime.launchRequests == 1)

        await next.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(30))
        try await waitFor("policy launch after session recovery") { await member.state == .running }
        try await next.waitForHostIdle()
        try #require(await !next.needsNetworkReset)
        try #require(await member.containerID == id)
        _ = await next.review(.container(fixture.owner, id))
        try #require(await next.hostRetries.entries.isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
    }
}


extension RecoveryContractTests {
    @Test func lostInitialDefinitionRetainsBothHostRetriesAcrossReopen() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()

        let clock = ManualClock()
        let first = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.definition)
        try await first.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        try #require(await peer.lostDefinitions == 1)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        #expect(try files.db.read { try $0.get(files.index)?.allocationAttempts } == nil)
        await first.beginShutdown()

        clock.advance(by: .seconds(80))
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(10))
        #expect(await peer.lostDefinitions == 1)
        await peer.set(.busy)
        clock.advance(by: .seconds(10))
        try await clock.waitForAlarm(in: .seconds(90))
        #expect(await next.hostRetries.entries[owner]?.final == false)
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(180))
        #expect(await next.hostRetries.entries[owner]?.final == true)

        await peer.set(.healthy)
        clock.advance(by: .seconds(180))
        try await next.waitForHostIdle()
        #expect(await runtime.launchRequests == 2)
        try await next.shutdown()
    }

    @Test func sessionOutageDoesNotSpendTheFinalHostRetry() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(180))
        let last = try #require(await next.hostRetries.entries[owner])
        try #require(last.final)

        await peer.set(.offline)
        clock.advance(by: .seconds(180))
        try await clock.waitForAlarm(in: .seconds(90))
        #expect(await next.hostRetries.entries[owner]?.attempt == last.attempt)
        #expect(await runtime.launchRequests == 1)
        await peer.set(.healthy)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        #expect(await runtime.launchRequests == 2)
        #expect(await next.hostRetries.entries.isEmpty)
        try await next.shutdown()
    }


    @Test(arguments: [Action.start, .restart, .down])
    func rejectedAdmissionPreservesHostRetry(_ action: Action) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        let original = try #require(await next.hostRetries.entries[owner])
        let member = try await next.workspace("demo").existing("app")
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let saved = try files.db.read { try $0.get(files.index) }
        await peer.set(.healthy)
        // Exercise both the command preparation path and direct admission.
        if action == .start { await member.markNetworkUnobserved() }
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_candidate BEFORE INSERT ON operation_participants
                BEGIN SELECT RAISE(ABORT, 'rejected candidate'); END;
                """
            )
        }
        let response = await next.handle(request(.project(action, nil, ["app"])))
        try files.db.update { try $0.execute("DROP TRIGGER reject_candidate") }
        try #require(response.code != 0 && response.operationID == nil, "\(response.stderr)")
        try #require(response.stderr.contains("rejected candidate"), "\(response.stderr)")
        let retained = try #require(await next.hostRetries.entries[owner])
        try #require(retained.attempt == original.attempt && retained.deadline == original.deadline)
        try #require(await member.permitsRestoration(original.attempt))
        try #require(try files.db.read { try $0.get(files.index) } == saved)
        clock.advance(by: .seconds(89))
        try #require(await runtime.launchRequests == 1)
        clock.advance(by: .seconds(1))
        try await next.waitForHostIdle()
        try #require(await runtime.launchRequests == 2)
        try #require(await member.state == .running)
        try await next.shutdown()
    }

    @Test(arguments: [Action.start, .restart, .up]) func explicitLaunchSupersedesOnlyItsOwnRetries(
        action: Action
    ) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRecovery/explicit/\(action.rawValue) -> respect prior retry"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await old.shutdown()
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        let waiting = try await next.workspace("demo").existing("app")
        try #require(try await !LogSource.canFinishFollowing([LogSource(controller: waiting)]))
        let command: Request.Command =
            action == .up
            ? .up(ProjectSpec(name: "demo", services: ["app": spec]), selected: ["app"], build: false)
            : .project(action, nil, ["app"])
        let response = await next.handle(request(command))
        let pending = await next.hostRetries.owners.count
        let before = await runtime.launchRequests
        let health = await next.handle(request(.health))
        let status = await next.handle(request(.status))
        await peer.set(.healthy)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        let state = try await next.workspace("demo").existing("app").state
        let count = await runtime.launchRequests
        try #require(response.code == 1)
        let preserved = action == .up
        try #require(pending == (preserved ? 1 : 0))
        try #require(health.stdout.contains("app: network retry") == preserved)
        try #require(status.stdout.contains("app\trestarting") == preserved)
        try #require(count == before + (preserved ? 1 : 0))
        try #require(state == (preserved ? .running : .stopped))
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func blockedDeadlinesRetainTheirBudgetAndIdentity() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/hostRecovery/schedule -> keep budget and reject stale completion"
        ])
        let clock = ManualClock()
        let first = clock.now
        let other = Owner(project: "other", service: "db")
        var authority = RestorationAuthority()
        let attempt = authority.begin(
            ContainerID(),
            afterDaemonRestart: true,
            revision: 0,
            reason: .policy,
            ports: ["127.0.0.1:8080"],
            dependencies: LaunchDependencies([], in: ProjectMembership(id: ProjectID(), assigned: [:]))
        )
        let peer = authority.begin(ContainerID(), afterDaemonRestart: true)
        var schedule = HostRetries()
        schedule.schedule([owner: attempt, other: peer], at: first)

        let due = first + .seconds(90)
        try #require(schedule.due(at: due - .milliseconds(1)) { _, _ in false }.isEmpty)
        var claims = Admission()
        let occupied = Resource.project("unrelated", ports: ["127.0.0.1:8080"])
        let entered = claims.claim([occupied], action: .start)
        try #require(entered)
        let unblocked = schedule.due(at: due) { claims.contains(.restoring($0, $1)) }
        try #require(unblocked == [other: peer])
        schedule.finish(unblocked, retry: unblocked, at: due)
        try #require(
            schedule.nextDeadline(at: due) { claims.contains(.restoring($0, $1)) } == due + .seconds(180)
        )

        claims.release([occupied])
        let deferred = schedule.due(at: due) { claims.contains(.restoring($0, $1)) }
        try #require(deferred == [owner: attempt])
        schedule.finish(deferred, retry: deferred, at: due)
        let last = schedule.due(at: due + .seconds(180)) { _, _ in false }
        try #require(last == [owner: attempt, other: peer])

        let replacement = authority.begin(ContainerID(), afterDaemonRestart: true)
        schedule.schedule([owner: replacement], at: due + .seconds(180))
        schedule.finish(last, retry: last, at: due + .seconds(180))
        try #require(schedule.owners == [owner])
        try #require(schedule.entries[owner]?.attempt == replacement)
        try trial.finish(.passed)
    }


    @Test func rollbackAfterVMLaunchFailurePreservesHostRetry() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRecovery/failedLaunch -> restore original deadline"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        let definition = ProjectSpec(name: "demo", services: ["app": spec])
        _ = try await old.workspace("demo").run(.up, specs: definition.services, selected: [])
        try await old.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        let original = try #require(await next.hostRetries.entries[owner])

        await peer.set(.healthy)
        await runtime.rejectLaunch(true)
        let result = await next.handle(request(.up(definition, selected: [], build: false)))
        try #require(result.code == 1 && result.stderr.contains("Injected start failure"))
        let preserved = try #require(await next.hostRetries.entries[owner])
        try #require(original.attempt == preserved.attempt && original.deadline == preserved.deadline)

        await runtime.rejectLaunch(false)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(await runtime.launchRequests == 3)
        try #require(await next.hostRetries.owners.isEmpty)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func retryCanReadAlreadyRunningDependency(waitForDependency: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRecovery/dependency/\(waitForDependency) -> resume admitted owners"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let db = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: waitForDependency ? connected.networks : []
        )
        let app = Spec(
            image: image,
            command: ["run"],
            networks: waitForDependency ? [] : connected.networks,
            dependsOn: ["db"]
        )
        _ = try await old.workspace("demo").run(.up, specs: ["db": db, "app": app], selected: [])
        try await old.shutdown()
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let target = ["app": try #require(try file.load()?.id)]
        _ = try file.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            restarting: target,
            localTargets: target
        )
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        let dependency = try await next.workspace("demo").existing("db")
        try #require(await dependency.state == (waitForDependency ? .stopped : .running))
        try #require(await next.hostRetries.owners.count == (waitForDependency ? 2 : 1))
        await peer.set(.healthy)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        let member = try await next.workspace("demo").existing("app")
        let state = await member.state
        try #require(try await member.pendingRestart() == nil)
        try #require(await next.hostRetries.owners.isEmpty)
        try #require(state == .running)
        try #require(await dependency.state == .running)
        try #require(await runtime.launchRequests == 4)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func successfulRetryCompletesStartupHandoff() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/wholeHome -> verify after retry"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        _ = try await old.workspace("other").run(
            .up,
            specs: ["worker": Spec(image: image, command: ["run"], restart: .always)],
            selected: []
        )
        try await old.shutdown()
        let marker = ShutdownHandoff(home: home)
        try marker.record(.network)
        for cycle in 1...4 {
            let clock = ManualClock()
            let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
            await peer.set(cycle == 4 ? .healthy : .busy)
            try await next.restore(StartupCleanup.run(in: home))
            if await next.hostWork != .idle {
                try await clock.waitForAlarm(in: .seconds(90))
                await peer.set(.healthy)
                clock.advance(by: .seconds(90))
                try await next.waitForHostIdle()
            }
            try #require(await runtime.launchRequests == 2 + cycle * 2)
            try #require(try marker.pending() == nil)
            try #require(await next.isolated.isEmpty)
            try await next.shutdown()
        }
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true]) func coldNetworkOwnershipIsPerService(tryStop: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRecovery/unobserved/stop=\(tryStop) -> resolve only the requested owner"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let names = ["demo", "other"]
        for name in names {
            let lan = NetworkConfig(name: "lan", subnet: name == "demo" ? "10.72.0.0/24" : "10.74.0.0/24")
            let spec = Spec(image: image, command: ["run"], networks: [Attachment(lan)])
            _ = try await old.workspace(name).run(.up, specs: ["app": spec], selected: [])
        }
        try await old.shutdown()
        for registration in try await peer.perform(.inspect).registrations.values {
            let held = try await peer.perform(.acquire(.init(registration: registration)))
            let binding = NetworkBinding(try #require(held.leases[registration.owner]))
            _ = try await peer.perform(.attach(binding))
            _ = try await peer.perform(.activate(binding))
        }
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog)
        await peer.set(.offline)
        try await next.restore(StartupCleanup.run(in: home))
        if tryStop {
            let offlineStop = await next.handle(request(.project(.stop, nil, ["app"])))
            try #require(offlineStop.code != 0)
            let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
            try #require(try file.load()?.manuallyStopped == true)
            let report = await next.handle(request(.health))
            try #require(report.stdout.contains("network observation pending"))
        }

        await peer.set(.healthy)
        if tryStop {
            let stop = await next.handle(request(.project(.stop, nil, ["app"])))
            let state = try await peer.perform(.inspect)
            try #require(stop.code == 0 && state.leases[owner] == nil && state.bindings[owner] == nil)
            try #require(state.leases.count == 1)
            try await next.shutdown()
            try trial.finish(.passed)
            return
        }
        for name in ["demo", "other", "other"] {
            let req = Request(project: name, service: "", command: .project(.down, nil, []))
            let r = await next.handle(req)
            let s = try await peer.perform(.inspect)
            try #require(s.leases.count == (name == "demo" ? 1 : 0))
            try #require(r.code == 0)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func explicitRestartReplacesUnsentRequest() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/hostRecovery/restartAgain -> supersede unsent request"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        _ = try await daemon.workspace("demo").run(.up, specs: ["app": connected], selected: [])
        let member = try await daemon.workspace("demo").existing("app")
        await peer.set(.advance)
        for i in 1...3 {
            let r = await daemon.handle(request(.project(.restart, nil, ["app"])))
            try #require(r.code == (i == 1 ? 1 : 0))
            if i > 1 {
                try #require(await member.state == .running)
                try #require(try await member.pendingRestart() == nil)
            }
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func busyProjectDoesNotSpendAnotherOwnersRetry(sharedDependency: Bool) async throws {
        let trial = try Evidence.Trial([
            sharedDependency
                ? "boundary/executed/hostRecovery/busy -> retry deferred and independent projects"
                : "boundary/executed/hostRecovery/busy -> independent services"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: connected.networks,
            dependsOn: sharedDependency ? ["local"] : []
        )
        let worker = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: [Attachment(NetworkConfig(name: "net", subnet: "10.74.0.0/24"))]
        )
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec, "local": offline], selected: [])
        _ = try await old.workspace("other").run(.up, specs: ["worker": worker], selected: [])
        try await old.shutdown()
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))
        clock.advance(by: .seconds(90))
        try await clock.waitForAlarm(in: .seconds(180))
        await peer.set(.healthy)
        await runtime.pauseNextLaunch()
        let local = Task { await next.handle(request(.project(.start, nil, ["local"]))) }
        try await runtime.waitForLaunch()
        clock.advance(by: .seconds(180))
        try await next.waitForHostIdle()
        let otherState = try await next.workspace("other").existing("worker").state
        let queued = await next.hostRetries.owners
        let health = await next.handle(request(.health))
        let appState = try await next.workspace("demo").existing("app").state
        await runtime.resumeLaunch()
        let completed = await local.value
        if sharedDependency {
            try #require(queued == [owner])
            try #require(health.stdout.contains("app: network retry"))
        } else {
            try #require(queued.isEmpty)
            try #require(appState == .running)
        }
        try #require(otherState == .running)
        try #require(completed.code == 0)
        let limit = ContinuousClock.now + .seconds(5)
        while await !next.hostRetries.owners.isEmpty {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(clock.pending == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func invalidInventoryPreservesRemoteReservations() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/damaged -> preserve reserved subnets"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await setup(runtime)
        let worker = Spec(
            image: image,
            command: ["run"],
            restart: .always,
            networks: [Attachment(NetworkConfig(name: "net", subnet: "10.74.0.0/24"))]
        )
        _ = try await old.workspace("demo").run(.up, specs: ["app": connected], selected: [])
        _ = try await old.workspace("other").run(.up, specs: ["worker": worker], selected: [])
        try await old.shutdown()
        let before = await runtime.networks.reservedSubnets()
        let store = try NetworkReservationStore(home: home, project: "demo")
        try store.db.update { try $0.write(store.key, Data("invalid".utf8)) }
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let after = await runtime.networks.reservedSubnets()
        try #require(before.contains("10.72.0.0/24"))
        try #require(before == after)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func retryCannotClearHandoffWithUnverifiedSibling() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/damagedSibling -> keep handoff"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let old = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await old.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        _ = try await old.workspace("other").run(.up, specs: ["local": offline], selected: [])
        try await old.shutdown()

        let marker = ShutdownHandoff(home: home)
        try marker.record(.network)
        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        await peer.set(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        let attempt = try #require(try marker.current())
        try #require(await next.hostWork != .idle)
        try await clock.waitForAlarm(in: .seconds(90))

        let store = try NetworkReservationStore(home: home, project: "other")
        try store.db.update { try $0.write(store.key, Data("invalid".utf8)) }
        await peer.set(.healthy)
        clock.advance(by: .seconds(90))
        try await next.waitForHostIdle()
        try #require(try await next.workspace("demo").existing("app").state == .running)
        try #require(try marker.current() == attempt)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test func newRestartCannotOverwriteDispatchedAttempt() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/hostRecovery/dispatched -> reject replacement"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let created = try await files.prepare(runtime.resolve(offline), runtime: runtime)
        let saved = try files.activatedFixture(created)
        let targets = [owner.service: saved.id]
        func begin() throws -> NetworkChange {
            try files.begin(
                NetworkChange(project: owner.project, requests: [:]),
                deleting: [:],
                declaration: nil,
                restarting: targets,
                localTargets: targets
            )
        }
        let old = try begin()
        try #require(throws: Problem.self) { try begin() }
        try #require(try files.restartIntent(saved.id) == .requested(old.id))
        let launch = UUID()
        try files.recordLaunch(saved.id, request: old.id, attempt: launch)
        try files.simulateCompletion(old.id)
        try #require(throws: Problem.self) { try begin() }
        try #require(try files.restartIntent(saved.id) == .dispatched(launch))
        try #require(try files.pendingOperations().isEmpty)
        try trial.finish(.passed)
    }
}

extension Daemon {
    func waitForHostIdle() async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while hostWork != .idle {
            guard ContinuousClock.now < deadline else { throw Problem("Host retry did not settle") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}


extension ResourceInventory {
    static func reconcile(
        _ plans: [Self],
        networks: any NetworkService,
        mode: Mode,
        networkReady: Bool = true,
        observed: NetworkSnapshot? = nil
    ) async throws -> Result {
        let inventory = try await classify(
            plans,
            networks: networks,
            mode: mode,
            networkReady: networkReady,
            observed: observed
        )
        return try await inventory.settle()
    }
}


extension LifecycleRegressionTests {
    @Test func failedColdReadPreservesTheRestorationReason() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/coldRead"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let first = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: first)
        try await send(.project(.stop, nil, []), to: first)
        let stopped = try await first.workspace("demo").existing("app")
        let late = try await stopped.planRestoration(afterDaemonRestart: true, interrupted: [], resuming: nil)
        try #require(late == nil)
        try #require(await !stopped.needsRestorationReview)
        try #require(await runtime.launchRequests == 1)
        try await first.shutdown()

        let file = try app
        let saved = try #require(try file.db.read { try $0.data(file.index) })
        var catalog = ImageOperation(clock: clock)
        catalog.afterInventory = { images in
            // The new daemon has registered the original owner but has not
            // yet classified its policy. Fail that read, not discovery.
            try #require(images.map(\.service) == ["app"])
            try file.db.update { try $0.write(file.index, Data()) }
        }
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let member = try await daemon.workspace("demo").existing("app")
        try #require(throws: (any Error).self) { try file.load() }
        try #require(await member.needsRestorationReview)
        try #require(await runtime.launchRequests == 1)

        try file.db.update { try $0.write(file.index, saved) }
        for _ in 0..<2 {
            for key in await daemon.discoverWork(.memory) { _ = await daemon.review(key) }
            _ = await daemon.review(.home)
            try await waitFor("restored after first read") { await member.state == .running }
            try #require(await runtime.launchRequests == 2)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func retryInitialPolicyAfterInternalAdmissionFailure() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/coldAdmission"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let old = try await fixture.setup(runtime)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: old)
        try await old.shutdown()
        let file = try app
        try file.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_first BEFORE INSERT ON operation_participants
                BEGIN SELECT RAISE(ABORT,'cold admission fault'); END
                """
            )
        }
        let clock = ManualClock(deliverAlarms: false)
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 1)
        try file.db.update { try $0.execute("DROP TRIGGER reject_first") }

        for _ in 0..<2 {
            clock.advance(by: .seconds(30))
            for key in await next.discoverWork(.memory) { _ = await next.review(key) }
            _ = await next.review(.home)
            try await waitFor("cold VM launched") {
                try await next.workspace("demo").existing("app").state == .running
            }
            try #require(await runtime.launchRequests == 2)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func shutdownReviewSurvivesInitialReadLossWithoutAnyVM() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/emptyShutdown"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        try await first.shutdown()
        let marker = ShutdownHandoff(home: home)
        try marker.record(.network)
        let before = try marker.current()

        let clock = ManualClock()
        await peer.set(.inspect)
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(try marker.current() == before)

        await daemon.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(30))
        try await waitFor("empty shutdown acknowledged") { try marker.pending() == nil }
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func preparedOwnerWithoutCandidateIsReexamined() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/knownProjectOrphan"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = HostRecoveryPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: first)
        try await first.shutdown()
        let file = try app
        let project = try file.networkDefinition().declaration
        var orphan = NetworkChange(project: "demo", requests: [:])
        orphan.desired = project
        orphan.base = project.revision
        _ = try await peer.perform(.prepare(orphan))
        try file.db.update { rows in
            try rows.execute(
                "CREATE TRIGGER denyClaim BEFORE INSERT ON network_windows BEGIN SELECT RAISE(ABORT,'blocked'); END"
            )
        }

        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(try await peer.perform(.inspect).transactions[orphan.id] == "demo")
        try #require(try file.pendingAbort() == nil)
        try file.db.update { try $0.execute("DROP TRIGGER denyClaim") }

        await daemon.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(300))
        let id = orphan.id
        try await waitFor("same-generation preparation recovered") {
            let view = try await peer.perform(.inspect)
            return view.transactions[id] == nil && view.receipts[id] == nil
        }
        try #require(try file.projectIdentity() == project.id)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func shutdownDoesNotSerializeIndependentGuests() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/independentShutdown"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let specs = ["a": fixture.offline, "b": fixture.offline]
        for name in ["demo", "other"] {
            _ = try await daemon.workspace(name).run(.up, specs: specs, selected: [])
        }
        let guests = await runtime.guests
        try #require(guests.count == 4)
        let started = AsyncStream<Owner>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        for (owner, guest) in guests {
            await guest.pauseBeforeStop {
                started.continuation.yield(owner)
                for await _ in release.stream {}
            }
        }
        let stop = Task { try await daemon.shutdown() }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            started.continuation.finish()
        }
        var entered = Set<Owner>()
        for await owner in started.stream {
            entered.insert(owner)
            if entered.count == guests.count { break }
        }
        timeout.cancel()
        release.continuation.finish()
        try await stop.value
        try #require(entered == Set(guests.keys))
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func coldAttachmentReviewCannotRetireALiveVM() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/network/coldReviewLive"])
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let result = await daemon.handle(request(.project(.up, ["app": connected], [])))
        try #require(result.code == 0)
        let observed = try await runtime.networks.perform(.inspect)
        let binding = try #require(observed.bindings[owner])
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let project = await daemon.runtime
        try #require(!(project.images is any NetworkAccess))
        try await #require(throws: StopSuperseded.self) {
            try await project.attachments.reconcile(binding, in: file, epoch: NetworkEpoch(observed))
        }
        try #require(try await runtime.networks.perform(.inspect).bindings[owner] == binding)
        try #require(await daemon.handle(request(.project(.stop, nil, []))).code == 0)
        try #require(try await runtime.networks.perform(.inspect).bindings[owner] == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private actor UnreleasedPeer: NetworkService {
    let network = FakeRuntime().networks
    var unavailable = true

    func recover() { unavailable = false }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .release = command, unavailable { throw Problem("Release deferred") }
        return try await network.perform(command)
    }
}


extension RecoveryContractTests {
    @Test func emptyObservationCannotConfirmALiveAllocation() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/network/absentObservation"])
        let channel = UnreleasedPeer()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(FakeRuntime(networkService: channel), clock: clock)
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        try #require(await daemon.handle(request(.project(.up, ["app": connected], []))).code == 0)
        let stop = request(.project(.stop, nil, []))
        try #require(await daemon.handle(stop).code == 2)
        let id = try #require(try file.load()?.id)
        let pending = try #require(try file.pendingNetworkRelease(id))
        let actual = try await channel.readOnlySnapshot()
        let retained = try #require(actual.leases[owner])
        var incomplete = actual
        incomplete.leases[owner] = nil
        let controller = try await daemon.workspace(owner.project).existing(owner.service)
        try await #require(throws: OwnershipConflict.self) {
            _ = try await controller.confirmInactiveRestoration(
                afterDaemonRestart: false,
                interrupted: [],
                observed: incomplete
            )
        }
        try #require(try file.pendingNetworkRelease(id) == pending)
        try #require(try await channel.readOnlySnapshot().leases[owner] == retained)
        await channel.recover()
        clock.advance(by: .seconds(31))
        _ = await daemon.review(.container(owner, id))
        try #require(await daemon.handle(stop).code == 0)
        try #require(try file.pendingNetworkRelease(id) == nil)
        try #require(try await channel.readOnlySnapshot().leases[owner] == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
