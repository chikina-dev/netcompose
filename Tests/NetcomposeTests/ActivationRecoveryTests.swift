import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func stopDuringInitialActivationUsesDurableDecision(committed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock())
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let app = try Controller(files: files, runtime: runtime)
        let spec = Spec(image: image, command: ["run"], restart: .unlessStopped)
        let request = try files.begin(
            NetworkChange(project: owner.project, requests: [owner: []]),
            creating: [owner.service],
            deleting: [:],
            declaration: nil
        )
        let change = try Change(.up, current: await app.observe(), resolved: await runtime.resolve(spec))
        let publication = BatchPublication(transaction: request.id)
        let lease = Lease(instance: InstanceID(), owner: owner, links: [], requests: [])
        let work = try await app.stageLaunch(change, gate: LaunchPublication(publication), reservation: lease)

        if committed {
            try await files.commitStaged(request.id, started: work, leases: [owner: lease])
        }
        await publication.holdUndecided(work, started: work)
        try await app.apply(.stop)
        let saved = try #require(try files.load())
        #expect(saved.manuallyStopped == committed)
        #expect((saved.pendingCreation == true) == !committed)
        #expect(try files.interruptedStops().isEmpty)
        try await app.shutdown()
        try await daemon.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        if committed {
            let restored = try await next.workspace(owner.project).existing(owner.service)
            #expect(await restored.state == .stopped)
        } else {
            let journal = RetirementJournal(home: home)
            let receipt = try #require(try journal.pending().first)
            try #require(receipt.id == saved.id && receipt.operation == request.id)
            try #require(try receipt.location(in: files.root) == .live)
            try #require(try files.load() == nil)
            try #require(try files.membership()?[owner.service] == .vacant)
            let down = await next.handle(self.request(.project(.down, nil, [])))
            #expect(down.code == 0)
            #expect(try journal.pending().isEmpty)
            #expect(try files.load() == nil)
        }
        #expect(await runtime.launchRequests == 1)
        try await next.shutdown()
    }


    enum ActivationLoss: CaseIterable {
        case committed, undecidedCommit, undecidedAbort, exitWhileUndecided
    }

    @Test(arguments: ActivationLoss.allCases)
    func activationReadFailureRetainsOwnership(_ loss: ActivationLoss) async throws {
        let committed = loss != .undecidedAbort
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        _ = try await project.run(.stop, selected: [])

        let app = try await project.existing("app")
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let record = try #require(try files.load())
        let request = try files.begin(
            NetworkChange(project: owner.project, requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: [owner.service: record.id]
        )
        let change = try Change(.start, current: await app.observe())
        let publication = BatchPublication(transaction: request.id)
        let work = try await app.stageLaunch(change, gate: LaunchPublication(publication))

        if committed {
            try await files.commitStaged(request.id, started: work, leases: [:])
        }
        let database = home.appendingPathComponent("metadata.db")
        let hidden = home.appendingPathComponent("metadata.offline")
        try FileManager.default.moveItem(at: database, to: hidden)
        do {
            defer { try? FileManager.default.moveItem(at: hidden, to: database) }
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: database) }
            if loss == .committed {
                await #expect(throws: RecoveryPending.self) {
                    try await PublicationResources(
                        request: request,
                        members: work.map(\.controller),
                        storage: files,
                        networks: runtime.networks,
                        queue: app.launches.resources
                    ).converge(on: app.launches.resources)
                }
            } else {
                await publication.holdUndecided(work, started: work)
                await #expect(throws: (any Error).self) {
                    try await app.settleActivation(request.id, committed: committed)
                }
            }
            #expect(await app.state == .starting)
        }

        if loss == .exitWhileUndecided {
            let guest = try #require(await runtime.current)
            await guest.exit(7)
            try await waitForActivation { await app.state == .exited }
            #expect(try files.restartHistory(record.id).lastExit == nil)
        }

        let snapshot = try await runtime.networks.perform(.inspect)
        try await project.reconcile(snapshot, operations: files.pendingOperations())
        #expect(try files.pendingOperations().isEmpty)
        let running = committed && loss != .exitWhileUndecided
        #expect(try await app.observe().hasGuest == running)
        if loss == .exitWhileUndecided {
            #expect(await app.state == .exited)
            #expect(try files.restartHistory(record.id).lastExit?.code == 7)
        } else {
            #expect(await app.state == (committed ? .running : .stopped))
        }
        #expect(publication.isPublished == committed)

        let retry = await daemon.handle(self.request(.project(.start, nil, ["app"])))
        #expect(retry.code == 0)
        #expect(await app.state == .running)
        #expect(await runtime.launchRequests == (running ? 2 : 3))
        try await daemon.shutdown()
    }


    @Test func deferredLaunchFailureCanBeStoppedAndRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        await network.interrupt(.commit)
        let result = await daemon.handle(request(.project(.up, ["app": spec], [])))
        try #require(result.code == 2)
        let app = try await daemon.workspace("demo").existing("app")

        await network.interrupt(nil)
        try await clock.waitForAlarm(in: .seconds(1))
        let vm = try #require(await runtime.current)
        await vm.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await runtime.rejectLaunch(true)
        clock.advance(by: .milliseconds(100))
        try await waitForActivation { await !app.hasRestartDeadline }
        try await Controller.withMutations([app]) { _ in }

        clock.advance(by: .milliseconds(900))
        // Publication can complete even if the separately admitted retry fails.
        try await waitForActivation { await app.state == .failed }
        try await Controller.withMutations([app]) { _ in }
        try #require(await daemon.confirmations.isEmpty)
        #expect(await runtime.launchRequests == 2)
        #expect(await app.state == .failed)
        #expect(await app.failure?.contains("Injected start failure") == true)
        #expect(try await network.perform(.inspect).leases[owner] == nil)

        await runtime.rejectLaunch(false)
        clock.advance(by: .seconds(3))
        try await waitForActivation { await daemon.confirmations.isEmpty }
        for action in [Action.stop, .down] {
            let response = await daemon.handle(request(.project(action, nil, ["app"])))
            #expect(response.code == 0, "\(response.stderr)")
        }
        #expect(await app.state == .absent)
        try await daemon.shutdown()
    }


    @Test func retainedRestartOwnsItsExitAfterAnAutomaticRetry() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let app = try await project.existing("app")
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())

        let original = try #require(await runtime.current)
        await original.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitForActivation { await app.state == .running }
        let prior = try #require(try files.restartHistory(record.id).dispatched)

        let input = try #require(
            RecoveryScenario.required.first {
                $0.operation == .restart && $0.primary.effect == .activateRecord
                    && $0.primary.timing == .before
            }
        )
        let fault = try #require(try DatabaseFault(in: home, fault: input.primary))
        let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try fault.remove()
        try #require(fault.observed(result.stderr), "\(result.stderr)")
        let latest = try #require(try files.restartHistory(record.id).dispatched)
        #expect(prior != latest)

        let replacement = try #require(await runtime.current)
        await replacement.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let history = try files.restartHistory(record.id)
        #expect(history.lastExit?.generation == latest)
        #expect(history.attempts == 0)
        #expect(await app.state == .exited)
        let recovery = await daemon.reconcile(.project("demo"))
        try #require(recovery.code == 0)
        clock.advance(by: .milliseconds(100))
        try await waitForActivation { await app.state == .running }
        #expect(await runtime.launchRequests == 4)
        try await daemon.shutdown()
    }

    private func waitForActivation(_ ready: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !(await ready()) {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
    }
}


extension RecoveryContractTests {
    /// Leave the launch exactly at the boundary where both the decision and
    /// the immediate read of its outcome have failed.
    private func launchWithoutDecision(
        _ action: Action,
        on app: Controller,
        files: ContainerFiles
    ) async throws {
        let admission = try await Controller.withMutations([app]) { slots in
            let item = try await app.memberDemand(action, spec: nil, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(item)], networks: app.networkService)
        }
        guard case .project(let graph) = admission else { throw Problem("Missing candidate") }
        var inventory = try CandidateInventory(graph)
        while let key = try await inventory.nextProposal() {
            if case .project = key { break }
            try await inventory.apply(key)
        }
        try await graph.holdDecision()
        try #require(await app.state == .starting)
        try #require(await app.rollbackLaunch(TransactionID()).isEmpty)
        try #require(try await app.observe().hasGuest)
    }

    @Test func manualStopAfterUnknownStartSurvivesRollbackAndReboot() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: .unlessStopped)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let app = try await project.existing("app")
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        let original = try #require(await runtime.current)
        await original.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))

        try await launchWithoutDecision(.start, on: app, files: files)
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 0)
        try #require(try files.load()?.manuallyStopped == true)

        let changed = Spec(image: image, command: ["different"], restart: .unlessStopped)
        let refused = await daemon.handle(request(.project(.up, ["app": changed], ["app"])))
        #expect(refused.code != 0)
        #expect(try files.pendingOperations().isEmpty)
        #expect(try files.load()?.manuallyStopped == true)
        try await daemon.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        #expect(try await next.workspace(owner.project).existing("app").state == .stopped)
        #expect(await runtime.launches == 2)
        try await next.shutdown()
    }

    @Test func rollbackCannotPublishAnUnverifiedReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let app = try await project.existing("app")
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        let id = try #require(try files.load()?.id)

        try await launchWithoutDecision(.restart, on: app, files: files)
        let attached = try await runtime.networks.perform(.inspect)
        let binding = try #require(attached.bindings[owner])
        try await runtime.networks.perform(.detach(binding))
        let start = request(.project(.start, nil, ["app"]))
        let blocked = await daemon.handle(start)
        #expect(blocked.code != 0)
        #expect(await app.state == .starting)
        #expect(try files.restartIntent(id) == .dispatched(binding.id))
        #expect(try files.pendingOperations().count == 1)

        try await runtime.networks.perform(.attach(binding))
        try await runtime.networks.perform(.activate(binding))
        let restored = await daemon.handle(start)
        #expect(restored.code == 0)
        #expect(await app.state == .running)
        #expect(try files.restartIntent(id) == nil)
        #expect(await runtime.launches == 2)
        try await daemon.shutdown()
    }

    @Test func replacementAttemptOwnsItsNextExit() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        let id = try #require(try files.load()?.id)
        let app = try await project.existing("app")

        await runtime.interruptNextLaunch(rejectStop: false)
        let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try #require(result.code != 0)
        try #require(await app.state == .running)
        let state = try await runtime.networks.perform(.inspect)
        let generation = try #require(state.bindings[owner]?.id)
        #expect(try files.restartHistory(id).dispatched == generation)
        let replacement = try #require(await runtime.current)
        await replacement.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        #expect(try files.restartHistory(id).lastExit?.generation == generation)
        clock.advance(by: .milliseconds(100))
        try await waitForActivation { await app.state == .running }
        #expect(await runtime.launchRequests == 4)
        try await daemon.shutdown()
    }

    @Test func journalCleanupFailureDoesNotResurrectRolledBackStorage() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let trigger = try WriteInterruption(in: home, diskCleanup: .before)
        let broken = Spec(image: image, command: ["fail-boot"])
        let failure = await daemon.handle(request(.project(.up, ["app": broken], [])))
        try trigger.remove()
        try #require(trigger.observed(failure.stderr))
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        #expect(try files.inspect().kind == .absent)
        #expect(try await daemon.workspace(owner.project).existing("app").state == .absent)

        let down = await daemon.handle(request(.project(.down, nil, [])))
        #expect(down.code == 0)
        let retry = await daemon.handle(request(.project(.up, ["app": offline], [])))
        #expect(retry.code == 0)
        #expect(try files.inspect().kind == .available)
        try await daemon.shutdown()
    }
}


extension RecoveryContractTests {
    @Test func replacementAdoptionNeverExposesTheWithdrawnBatch() async throws {
        let trial = try Evidence.Trial(["boundary/executed/activation/independentAdoption"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_decision BEFORE UPDATE OF committed ON operations
                WHEN NEW.committed=1 BEGIN SELECT RAISE(ABORT,'decision rejected'); END
                """
            )
        }
        let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try #require(result.code != 0 && result.stderr.contains("decision rejected"))
        try files.db.update { try $0.execute("DROP TRIGGER reject_decision") }
        let gate = try #require(await runtime.gates.last)
        let saved = try #require(try files.db.read { try $0.get(files.index) })
        let transfer = try #require(saved.head?.adoption)
        try #require(transfer.attempt == saved.launchGeneration)
        try #require(transfer.candidate == gate.batch.transaction)
        try #require(transfer.decision == gate.transaction && gate.transaction != gate.batch.transaction)
        try #require(!gate.batch.isPublished && gate.isPublished)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
