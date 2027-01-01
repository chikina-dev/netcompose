import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import TestModel
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    func runIncident(_ incident: Incident, trace: inout RecordedTrace) async throws {
        trace.mark("fault")
        switch incident {
        case .stopDuringUnrelatedUp: try await runIsolatedStop(trace: &trace)
        case .subscriberCancellation: try await runCancelledSubscriber(trace: &trace)
        case .interveningMutation: try await runIntervening(trace: &trace)
        case .coldParallel, .warmParallel:
            try await runParallel(cold: incident == .coldParallel, trace: &trace)
        case .missingStopEvidence: try await ProjectTransactionTests().runStopProof(trace: &trace)
        case .invalidMigration, .migrationResume:
            try await ProjectTransactionTests().runMigration(
                invalid: incident == .invalidMigration,
                trace: &trace
            )
        case .changedOwner, .replacementImage:
            try await ImageRemovalTests().runReplacement(
                ownerChanged: incident == .changedOwner,
                trace: &trace
            )
        case .interruptedStop, .completedStop:
            try await runBatchStop(interrupted: incident == .interruptedStop, trace: &trace)
        case .remoteOnlyLease: try await runLeaseOwner(trace: &trace)
        case .previewTransaction: try await runPreview(trace: &trace)
        case .resetFence, .shutdownFence: try await runFence(reset: incident == .resetFence, trace: &trace)
        case .exitFirst, .disconnectFirst:
            try await runDisconnect(exitFirst: incident == .exitFirst, trace: &trace)
        case .invalidIndex, .damagedConfig:
            try await runIndexDamage(damageConfig: incident == .damagedConfig, trace: &trace)
        case .resetBeforeRestore: try await runFailedReset(trace: &trace)
        case .shutdownDuringRecovery: try await runClosingRecovery(trace: &trace)
        case .subnetRelease: try await runSubnetRelease(trace: &trace)
        case .orphanBinding: try await runOrphanBinding(trace: &trace)
        case .unpublishedLogs: try await runFailedCreation(trace: &trace)
        case .builderRetirement, .builderCleanupFailure:
            try await BuilderVMTests().runRetirement(
                cleanupFails: incident == .builderCleanupFailure,
                trace: &trace
            )
        }
    }


    @Test(arguments: [true, false])
    func coldStartDistinguishesInterruptedStopFromCompletedStop(interrupted: Bool) async throws {
        try await RecordedScenario.incident(interrupted ? .interruptedStop : .completedStop).verify()
    }

    func runBatchStop(interrupted: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let project = await previous.workspace("demo")
        let spec = Spec(image: image, command: ["run"], restart: .always)
        _ = try await project.run(.up, specs: ["a": spec, "b": spec], selected: [])
        let last = try #require(await runtime.current)
        await last.rejectStop(interrupted)
        let result = await previous.handle(request(.project(.stop, nil, [])))
        trace.mark("stop")
        trace.check("accepted", expected: true, actual: (result.code != 0) == interrupted)
        await last.rejectStop(false)
        try await previous.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await next.reconcile(.project("demo"))
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("launches", expected: interrupted ? 2 : 4, actual: await runtime.launchRequests)
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
        }
        try await next.shutdown()
    }

    @Test(arguments: [false, true])
    func failedRestartStopResumesOnlyAfterConfirmation(loseReply: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let guest = try #require(await runtime.current)
        await guest.rejectStop(true)
        await #expect(throws: Problem.self) { try await project.run(.restart, selected: []) }
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(await runtime.launchRequests == 1)
        await guest.rejectStop(false)
        if loseReply { await guest.loseDetach() }
        for _ in 0..<2 {
            let result = await daemon.reconcile(reconciliation)
            #expect(result.code == 0, "\(result.stderr)")
            #expect(await guest.code == 0)
            #expect(await runtime.launchRequests == 2)
            #expect(try await project.existing("app").state == .running)
        }
        try await daemon.shutdown()
    }

    @Test(arguments: [false, true])
    func foregroundExitAndDisconnectDuringCommit(exitFirst: Bool) async throws {
        try await RecordedScenario.incident(exitFirst ? .exitFirst : .disconnectFirst).verify()
    }

    @Test(arguments: [false, true])
    func confirmationAfterForegroundExitAndDisconnect(exitFirst: Bool) async throws {
        var trace = RecordedTrace(input: .incident(exitFirst ? .exitFirst : .disconnectFirst))
        try await runDisconnect(exitFirst: exitFirst, automaticFirst: true, trace: &trace)
        try #require(trace.failure == nil)
    }

    private func runDisconnect(
        exitFirst: Bool,
        automaticFirst: Bool = false,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        let definition = ProjectSpec(name: owner.project, services: ["app": spec])
        let command = request(.foregroundUp(definition, selected: [], build: false))
        let io = SessionIO { _, _ in }
        await network.onLostCommit {
            let vm = try #require(await runtime.current)
            if exitFirst { await vm.exit(1) }
            io.disconnect()
            if !exitFirst { await vm.exit(1) }
        }
        try #require(await daemon.endpoint.streams.stream(command, io: io) == 2)
        try #require(io.disconnected)
        // A VM can stop while its project still owns the confirmation slot.
        // Replay manual recovery before the timer, or wait for the specific
        // confirmation to finish before checking that recovery is idempotent.
        let pending = try #require(try ContainerFiles.pending(in: home)[owner.project])
        try #require(await daemon.confirmations[pending.change.id] != nil)
        if automaticFirst {
            clock.advance(by: .seconds(1))
            try await daemon.waitForConfirmations([pending.change.id])
            try #require(try ContainerFiles.pending(in: home).isEmpty)
            try #require(try await network.perform(.inspect).bindings.isEmpty)
            try #require(await runtime.launchRequests == 1)
        }
        trace.mark("recover")
        let reconciliation = Daemon.Reconciliation.project("demo")
        let result = await daemon.reconcile(reconciliation)
        trace.check("exit code", expected: 0, actual: Int(result.code))
        trace.check("launch requests", expected: 1, actual: await runtime.launchRequests)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        trace.check("manual stop", expected: true, actual: try files.load()?.manuallyStopped == true)
        trace.check(
            "no bindings",
            expected: true,
            actual: try await network.perform(.inspect).bindings.isEmpty
        )
        try await daemon.shutdown()
    }

    @Test func unknownNetworkOwnerIsReportedAndNeverReassigned() async throws {
        try await RecordedScenario.incident(.remoteOnlyLease).verify()
    }

    func runLeaseOwner(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let change = NetworkChange(project: owner.project, requests: [owner: connected.networks])
        let state = try await runtime.networks.perform(.prepare(change))
        let lease = try #require(state.leases[owner])
        try await runtime.networks.perform(.commit(change.id))

        let preview = await daemon.handle(request(.health))
        let health = await daemon.handle(request(.health))
        for (step, report) in [("preview", preview), ("status", health)] {
            trace.mark(step)
            trace.check("exit code", expected: 0, actual: Int(report.code))
            trace.check("blocked", expected: true, actual: report.stdout.contains("demo: Blocked"))
            try #require(report.stdout.contains("pending operations 1,"))
            let reported = report.stdout.contains("demo/app: unresolved network owner")
            trace.check("owner", expected: true, actual: reported)
        }
        let before = try await runtime.networks.perform(.inspect)
        trace.check("unchanged", expected: true, actual: before.leases[owner] == lease)

        trace.mark("recover")
        let homeRecovery = Daemon.Reconciliation.networkChanged
        let result = await daemon.reconcile(homeRecovery)
        trace.check("blocked", expected: true, actual: result.code != 0)
        trace.check("reason", expected: true, actual: result.stderr.contains("unresolved network owner"))
        let after = try await runtime.networks.perform(.inspect)
        trace.check("retained", expected: true, actual: after.leases[owner] == lease)

        trace.mark("release")
        try await runtime.networks.perform(.release(lease))
        trace.check("exit code", expected: 0, actual: Int(await daemon.reconcile(homeRecovery).code))
        try await daemon.shutdown()
    }

    @Test func previewDoesNotConsumeAPreparedTransaction() async throws {
        try await RecordedScenario.incident(.previewTransaction).verify()
    }

    func runPreview(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        let prepared = try await runtime.networks.perform(.prepare(change))
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let preview = await daemon.handle(request(.health))
            trace.check("exit code", expected: 0, actual: Int(preview.code))
            trace.check("report", expected: true, actual: preview.stdout.contains("demo: Pending"))
            let after = try await runtime.networks.perform(.inspect)
            trace.check("pending", expected: true, actual: after.transactions[change.id] == "demo")
            trace.check("leases", expected: true, actual: after.leases == prepared.leases)
            trace.check("session", expected: true, actual: after.session == prepared.session)
        }
        trace.mark("recover")
        let result = await daemon.reconcile(.project("demo"))
        trace.check("exit code", expected: 0, actual: Int(result.code))
        trace.check(
            "released",
            expected: true,
            actual: try await runtime.networks.perform(.inspect).leases.isEmpty
        )
        try await daemon.shutdown()
    }

    @Test func automaticConfirmationLimitDoesNotBlockManualDecision() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let request = NetworkChange(project: "demo", requests: [owner: connected.networks])
        let change = try files.begin(request, deleting: [:], declaration: nil)
        try await runtime.networks.perform(.prepare(change))

        let clock = ManualClock()
        for delay in [0, 3, 10] {
            clock.advance(by: .seconds(delay))
            let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
            try reopened.reserveDecision(
                DecisionAttempt(
                    id: change.id,
                    subject: .candidate(nil),
                    dispatch: NetworkDispatch(automatic: true, clock: clock)
                )
            )
        }
        #expect(throws: Problem.self) {
            try files.reserveDecision(
                DecisionAttempt(
                    id: change.id,
                    subject: .candidate(nil),
                    dispatch: NetworkDispatch(automatic: true, clock: ContinuousClock())
                )
            )
        }
        let daemon = try await makeDaemon(runtime)
        try await daemon.restore(StartupCleanup.run(in: home))
        #expect(try await runtime.networks.perform(.inspect).transactions[change.id] == owner.project)
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.reconcile(reconciliation).code == 0)
        #expect(try await runtime.networks.perform(.inspect).transactions.isEmpty)
        #expect(try files.pendingOperation() == nil)
        try await daemon.shutdown()
    }

    @Test func missingReservationRowDoesNotMasqueradeAsAnEmptyDeclaration() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let store = try NetworkReservationStore(home: home, project: "demo")
        let original = try store.load()
        try store.db.update { try $0.put(store.key, nil) }
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(await daemon.handle(request(.health)).stdout.contains("Quarantined"))
        try store.db.update { try $0.put(store.key, original) }
        #expect(await daemon.reconcile(reconciliation).code == 0)
        #expect(await daemon.handle(request(.health)).stdout.contains("Healthy"))
        try await daemon.shutdown()
    }

    @Test func restartIsolatesFailedDependenciesAndKeepsIndependentWork() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let project = try await setup(runtime).workspace("demo")
        _ = try await project.run(.up, specs: ["db": offline], selected: [])
        let db = try #require(await runtime.current)
        let web = Spec(image: image, command: ["serve"], dependsOn: ["db"])
        let specs = ["db": offline, "web": web, "worker": offline]
        _ = try await project.run(.up, specs: specs, selected: [])
        await db.rejectStop(true)
        let failures = try await #require(throws: ServiceResults.self) {
            try await project.run(.restart, selected: [])
        }
        #expect(failures.code == 1)
        #expect(failures.succeeded.map(\.service) == ["worker"])
        #expect(failures.description.contains("web: Waiting for db"))
        #expect(try await project.existing("web").state == .stopped)
        #expect(try await project.existing("worker").state == .running)
        #expect(await runtime.launches == 4)
        await db.rejectStop(false)
        _ = try await project.run(.down, selected: [])
    }

    @Test func stopInterruptsAnAlreadyDispatchedRestart() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        _ = try await daemon.workspace("demo").run(.up, specs: ["app": offline], selected: [])
        await runtime.pauseNextLaunch()
        let restart = Task { await daemon.handle(request(.project(.restart, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let end = ContinuousClock.now + .seconds(5)
        let stop = Task { await daemon.handle(request(.project(.stop, nil, ["app"]))) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        while try files.load()?.manuallyStopped == false && ContinuousClock.now < end { await Task.yield() }
        #expect(try files.load()?.manuallyStopped == true)
        await runtime.resumeLaunch()
        #expect(await restart.value.code != 0)
        #expect(await stop.value.code == 0)
        #expect(await runtime.current?.code == 0)
        #expect(await runtime.launches == 2)
        try await daemon.shutdown()
    }

    @Test(arguments: [false, true], RestartPolicy.examples())
    func interruptedExplicitRestartRespectsDispatchEvidence(sent: Bool, policy: RestartPolicy) async throws {
        try await RecordedScenario.interruptedRestart(policy, sent: sent).verify()
    }

    func runRestart(_ policy: RestartPolicy, sent: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: policy)
        _ = try await previous.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await previous.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(change, deleting: [:], declaration: nil, restarting: ["app": record.id])
        let attempt = UUID()
        if sent { try files.recordLaunch(record.id, request: change.id, attempt: attempt) }

        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        trace.mark(sent ? "dispatched" : "requested")
        try await daemon.restore(StartupCleanup.run(in: home))
        let reconciliation = Daemon.Reconciliation.project("demo")
        let resumes = !sent || policy == .always || policy == .unlessStopped
        trace.check("launches", expected: resumes ? 2 : 1, actual: await runtime.launches)

        trace.mark("recover")
        trace.check("exit code", expected: 0, actual: Int(await daemon.reconcile(reconciliation).code))
        trace.check("intent cleared", expected: true, actual: try files.restartIntent(record.id) == nil)
        if !resumes {
            trace.check("launches", expected: 1, actual: await runtime.launches)
            trace.mark("explicit restart")
            let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
            trace.check("exit code", expected: 0, actual: Int(result.code))
        }
        trace.check("launches", expected: 2, actual: await runtime.launches)
        try await daemon.shutdown()
    }

    @Test func allStopIntentsPrecedeTheFirstGuestStop() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let project = try await setup(runtime).workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "b": offline], selected: [])
        let last = try #require(await runtime.current)
        let files = try ["a", "b"].map { try ContainerFiles(home: home, project: "demo", service: $0) }
        await last.observeStop { () throws -> Void in
            let records = try files.map { try $0.load() }
            #expect(records.allSatisfy { $0?.manuallyStopped == true })
        }
        _ = try await project.run(.stop, selected: [])
    }

    @Test func automaticBudgetSurvivesColdStartsAndAllowsManualRepair() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let first = try await setup(runtime)
        let catalog = await first.catalog
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        _ = try await first.workspace("demo").run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()

        await network.denyReservations(true)
        var wallNow = Date()
        for cycle in 0..<4 {
            let clock = ManualClock(wallNow: wallNow)
            let next = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
            try await next.restore(StartupCleanup.run(in: home))
            try #require(await network.allocations == max(1, cycle))
            if cycle == 1 || cycle == 2 {
                let wait = try #require(await next.hostRetries.entries[owner])
                try #require(wait.final == (cycle == 2))
                let delay = clock.now.duration(to: wait.deadline)
                try await clock.waitForAlarm(in: delay)
                clock.advance(by: delay)
                try await LifecycleRegressionTests().waitFor("next host allocation") {
                    guard await network.allocations == cycle + 1 else { return false }
                    return await next.hostWork.kind != .running
                }
            }
            try await next.shutdown()
            wallNow = clock.wallNow
        }
        #expect(await network.allocations == 3)
        await network.denyReservations(false)
        let manual = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await manual.restore(StartupCleanup.run(in: home))
        #expect(await runtime.launches == 1)
        #expect(await manual.reconcile(.project("demo")).code == 0)
        #expect(await runtime.launches == 1)
        #expect(await manual.handle(request(.project(.start, nil, ["app"]))).code == 0)
        #expect(await runtime.launches == 2)
        try await manual.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await next.restore(StartupCleanup.run(in: home))
        #expect(await runtime.launches == 3)
        try await next.shutdown()
    }

    @Test(arguments: [false, true])
    func staleRequestCannotCreateResourcesAfterRetirement(reset: Bool) async throws {
        try await RecordedScenario.incident(reset ? .resetFence : .shutdownFence).verify()
    }

    func runFence(reset: Bool, trace: inout RecordedTrace) async throws {
        let manager = FakeRuntime().networks
        let initial = try await manager.perform(.inspect)
        let previous = initial.session
        let rotate = SessionHandoff(instance: manager.instance, previous: previous)
        let next = try await manager.receive(reset ? .handoff(rotate) : .retireRequests, session: previous)
        trace.mark("retire")
        trace.check("changed", expected: true, actual: next.session != previous)

        let late = try await manager.reserve([owner: connected.networks])
        let lease = try #require(late[owner])
        if reset {
            let replay = try await manager.receive(.handoff(rotate), session: previous)
            trace.check("idempotent handoff", expected: true, actual: replay.session == next.session)
        }

        let requests = RetiredRequests(initial: initial, lease: lease)
        var refused = Set<NetworkCommand.Kind>()
        for kind in NetworkCommand.Kind.allCases {
            trace.mark("late-\(kind.rawValue)")
            let command = try requests.command(kind)
            trace.check("matching request", expected: true, actual: command.kind == kind)

            if kind == .inspect {
                let snapshot = try await manager.receive(command, session: previous)
                trace.check("current", expected: true, actual: snapshot.session == next.session)
                continue
            }

            do {
                _ = try await manager.receive(command, session: previous)
            } catch let problem as Problem {
                guard problem.description == "Expired network request" else { throw problem }
                refused.insert(command.kind)
            }
            trace.check("expired", expected: true, actual: refused.contains(kind))
        }

        trace.mark("late")
        let mutations = Set(NetworkCommand.Kind.allCases).subtracting([.inspect])
        trace.check("all mutations rejected", expected: true, actual: refused == mutations)
        let after = try await manager.perform(.inspect)
        trace.check("transactions", expected: 0, actual: after.transactions.count)
        trace.check("preserved", expected: true, actual: after.leases == late)
        trace.check("bindings", expected: 0, actual: after.bindings.count)
        trace.check("current", expected: true, actual: after.session == next.session)
        trace.check("subnets", expected: 0, actual: await manager.reservedSubnets().count)
        try await manager.perform(.release(lease))
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        _ = try await manager.receive(.prepare(change), session: next.session)
        try await manager.perform(.abort(change.id))
    }

    @Test func resetMustCompleteBeforeRestoringConnections() async throws {
        try await RecordedScenario.incident(.resetBeforeRestore).verify()
    }

    private func runFailedReset(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await makeDaemon(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        _ = try files.activatedFixture(record)
        await network.interrupt(.reset)
        try await daemon.restore(StartupCleanup.run(in: home))
        trace.check("no launch", expected: true, actual: await runtime.launches == 0)
        let reconciliation = Daemon.Reconciliation.project("demo")
        trace.check("blocked", expected: true, actual: await daemon.reconcile(reconciliation).code != 0)
        await network.interrupt(nil)
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            trace.check("recovered", expected: true, actual: await daemon.reconcile(reconciliation).code == 0)
        }
        trace.check("reset count", expected: true, actual: await network.resets == 1)
        trace.check("handoff does not launch", expected: 0, actual: await runtime.launches)
        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        trace.check("start", expected: 0, actual: Int(start.code))
        trace.check("launches", expected: true, actual: await runtime.launches == 1)
        try await daemon.shutdown()
    }

    @Test func fullDownKeepsSubnetReleaseUntilAcknowledged() async throws {
        try await RecordedScenario.incident(.subnetRelease).verify()
    }

    private func runSubnetRelease(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let daemon = try await setup(FakeRuntime(networkService: network))
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(
            .up,
            specs: ["app": offline],
            selected: [],
            source: .compose(unattached: [lan])
        )
        trace.check("reserved", expected: true, actual: await network.reserved == [lan.subnet!])
        await network.interrupt(.offline)
        try await #require(throws: RecoveryPending.self) { try await project.run(.down, selected: []) }
        trace.check(
            "pending",
            expected: true,
            actual: try ContainerFiles.unfinishedProjects(in: home).contains(owner.project)
        )
        await network.interrupt(nil)
        trace.check(
            "recovered",
            expected: true,
            actual: await daemon.reconcile(.project("demo")).code == 0
        )
        trace.check("released", expected: true, actual: await network.reserved.isEmpty)
        trace.check(
            "no pending work",
            expected: true,
            actual: try ContainerFiles.unfinishedProjects(in: home).isEmpty
        )
        try await daemon.shutdown()
    }

    @Test func shutdownDuringObservationCannotResumeRecovery() async throws {
        try await RecordedScenario.incident(.shutdownDuringRecovery).verify()
    }

    private func runClosingRecovery(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime)
        _ = try await daemon.workspace(owner.project).run(.up, specs: ["app": connected], selected: [])
        await network.interrupt(.holdInspection)
        let pending = Task { await daemon.reconcile(.project("demo")) }
        for await _ in network.inspecting.stream {}
        await daemon.beginShutdown()
        let closing = Task { try await daemon.shutdown() }
        network.resume.continuation.finish()
        try await closing.value
        trace.mark("closed")
        trace.check("blocked", expected: true, actual: await pending.value.code != 0)
        let snapshot = try await network.perform(.inspect)
        trace.check("leases", expected: true, actual: snapshot.leases.isEmpty)
        trace.check("bindings", expected: true, actual: snapshot.bindings.isEmpty)
        trace.check("launches", expected: true, actual: await runtime.launches == 1)
    }

    @Test(arguments: [false, true])
    func emptyIndexCannotDisableOtherProjects(damageConfig: Bool) async throws {
        try await RecordedScenario.incident(damageConfig ? .damagedConfig : .invalidIndex).verify()
    }

    private func runIndexDamage(damageConfig: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        _ = try await previous.workspace("demo").run(.up, specs: ["app": offline], selected: [])
        try await previous.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let directory = try files.directory
        let key = Key<String>("containers/demo", "app")
        try Database(home: home).update { try $0.write(key, Data()) }
        if damageConfig { try Data().write(to: directory.appendingPathComponent("config.json")) }

        let next = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let up = Request(project: "healthy", service: "app", command: .lifecycle(.up, offline))
        trace.check("healthy", expected: true, actual: await next.handle(up).code == 0)
        trace.check(
            "blocked",
            expected: true,
            actual: await next.reconcile(.project("demo")).code != 0
        )
        trace.check(
            "disk preserved",
            expected: true,
            actual: FileManager.default.fileExists(atPath: directory.path)
        )
        try await next.shutdown()
    }

    @Test func unpublishedLogsStayHiddenUntilFailedCreationIsRemoved() async throws {
        try await RecordedScenario.incident(.unpublishedLogs).verify()
    }

    private func runFailedCreation(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        await runtime.pauseNextLaunch(after: 1, service: "b")
        let failing = Spec(image: image, command: ["fail-boot"])
        let task = Task { try await project.run(.up, specs: ["a": offline, "b": failing], selected: []) }
        try await runtime.waitForLaunch()
        let guest = try #require(await runtime.current)
        await guest.rejectStop(true)
        let directory = guest.disk.deletingLastPathComponent()
        for stream in ["stdout.log", "stderr.log"] {
            try Data("unpublished".utf8).write(to: directory.appendingPathComponent(stream))
        }
        await runtime.resumeLaunch()
        try await #require(throws: (any Error).self) { try await task.value }

        let member = try await project.existing("a")
        try await #require(throws: Problem.self) { try await member.openLogs() }
        trace.mark("retry stop")
        await guest.rejectStop(false)
        let reconciliation = Daemon.Reconciliation.project("demo")
        trace.check("pending", expected: true, actual: await daemon.reconcile(reconciliation).code != 0)
        trace.check("stopped", expected: true, actual: await guest.code == 0)
        trace.check(
            "preview",
            expected: true,
            actual: await daemon.handle(request(.health)).stdout.contains("cleanup")
        )
        trace.check(
            "status",
            expected: true,
            actual: await daemon.handle(request(.health)).stdout.contains("pending operations 1")
        )
        _ = try await project.run(.down, selected: [])
        trace.check("recovered", expected: true, actual: await daemon.reconcile(reconciliation).code == 0)
        try await daemon.shutdown()
    }

    @Test func networkOnlyBindingAfterRollbackIsRetiredBeforeAbort() async throws {
        try await RecordedScenario.incident(.orphanBinding).verify()
    }

    private func runOrphanBinding(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let change = NetworkChange(project: "demo", requests: [owner: connected.networks])
        let snapshot = try await runtime.networks.perform(.prepare(change))
        let lease = try #require(snapshot.leases[owner])
        try await runtime.networks.perform(.attach(NetworkBinding(lease)))
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        _ = try files.begin(change, deleting: [:], declaration: nil)
        try files.deferAbort(change.id)

        let daemon = try await setup(runtime)
        let reconciliation = Daemon.Reconciliation.project("demo")
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            trace.check("recovered", expected: true, actual: await daemon.reconcile(reconciliation).code == 0)
            let after = try await runtime.networks.perform(.inspect)
            trace.check("transactions", expected: true, actual: after.transactions.isEmpty)
            trace.check("binding", expected: true, actual: after.bindings[owner] == nil)
            trace.check("lease", expected: true, actual: after.leases[owner] == nil)
        }
        _ = try await daemon.workspace("demo").run(.up, specs: ["app": connected], selected: [])
        try await daemon.shutdown()
    }
}


/// Requests from the retired session, including attempts to change the new owner's lease.
private struct RetiredRequests {
    let initial: NetworkSnapshot
    let lease: Lease
    let change: NetworkChange
    let registration: NetworkRegistration

    init(initial: NetworkSnapshot, lease: Lease) {
        self.initial = initial
        self.lease = lease

        var declaration = Declaration()
        var change = NetworkChange(project: lease.owner.project, requests: [lease.owner: lease.requests])
        declaration.apply(change, deleting: [], reservations: nil)
        change.desired = declaration
        change.instance = initial.instance
        change.order = RegistrationOrder(session: initial.session, number: 1)
        self.change = change
        registration = NetworkRegistration(
            owner: lease.owner,
            identity: .container(declaration.id, ContainerID()),
            requests: lease.requests,
            instance: initial.instance
        )
    }

    func command(_ kind: NetworkCommand.Kind) throws -> NetworkCommand {
        switch kind {
        case .inspect: return .inspect
        case .retireRequests: return .retireRequests
        case .handoff: return .handoff(.init(instance: initial.instance, previous: initial.session))
        case .acknowledge: return .acknowledge(.init(instance: initial.instance, transaction: change.id))

        case .prepare: return .prepare(change)
        case .cancelPrepare:
            return .cancelPrepare(try #require(try PrepareTarget(change)), try #require(change.order))
        case .commit: return .commit(change.id)
        case .abort: return .abort(change.id)
        case .claimAbort: return .claimAbort(change.id, initial.instance, change.desired?.id, UUID())

        case .builder:
            let link = try #require(lease.requests.first)
            return .builder(try BuilderRegistration(.register, id: BuilderID(), link: link, after: initial))
        case .define:
            let desired = try #require(change.desired)
            return .define(.init(project: change.project, declaration: desired, reservations: .init()))
        case .acquire: return .acquire(.init(registration: registration))
        case .advance: return .advance(registration, UUID())

        case .attach: return .attach(NetworkBinding(lease))
        case .activate: return .activate(NetworkBinding(lease))
        case .detach: return .detach(NetworkBinding(lease))
        case .release: return .release(lease)

        case .restore:
            let spec = Spec(image: "app", command: ["run"], networks: lease.requests)
            let project = ProjectSpec(name: change.project, services: [lease.owner.service: spec])
            var requests = RestorationRequest.requests([project], reservations: [:])
            requests[0].registration = registration
            return .restore(requests)
        case .declare: return .declare(change.project, ["10.2.0.0/24"])
        case .exclude: return .exclude(UUID(), ["10.3.0.0/24"])
        }
    }
}
