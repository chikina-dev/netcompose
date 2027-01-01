import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestSupport
import Testing

@_spi(Persistence) @_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = StopVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery


private struct StopDelivery {
    struct Interrupted: Error {}
    let delivery: Delivery

    func send(_ operation: () async throws -> Void) async throws {
        var completed = false
        do {
            if delivery == .before { throw Interrupted() }
            try await operation()
            completed = true
            if delivery == .after { throw Interrupted() }
            try #require(delivery == .success)
        } catch is Interrupted {
            try #require(delivery != .success)
        }
        try #require(completed == (delivery != .before))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ControllerMutationTests {
    private let fixture = RecoveryContractTests()
    private var home: URL { fixture.home }
    private let runtime = FakeRuntime()
    private let spec = Spec(image: "app", command: ["run"])

    private func files(_ name: String = "app") throws -> ContainerFiles {
        try ContainerFiles(home: home, project: "demo", service: name)
    }

    @Test func stopIntentExploresEveryEdge() throws {
        try Scope.verifyExploration(
            from: [.none],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: { step in
                var state = step.state
                switch Scope.expected(state, step.input) {
                case .allow:
                    guard state.apply(step.input) else { throw Problem("Unexpected rejection") }
                case .deny:
                    guard !state.apply(step.input) else { throw Problem("Unexpected stop acknowledgement") }
                case .write(let effect, let expected):
                    guard state.decide(step.input) == .perform(effect) else {
                        throw Problem("Wrong stop effect")
                    }
                    var probe = EffectProbe(effect, delivery: step.outcome)
                    do {
                        try probe.perform(effect) {
                            guard state.apply(step.input), state == expected else {
                                throw Problem("Wrong stop result")
                            }
                        }
                    } catch is EffectProbe<Effect>.Interrupted {}
                    guard probe.reached else { throw Problem("Missing stop boundary") }
                }
                return state
            }
        )
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func interruptedStopCanBeRetried(_ effect: Effect, _ delivery: Delivery) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let result = await daemon.handle(fixture.request(.project(.up, ["app": fixture.offline], [])))
        try #require(result.code == 0)
        let app = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let saved = try #require(try files.load())
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let applied = delivery != .before

        // Lose the result of the real call. Never report an interruption
        // unless the receiver completed exactly the expected prefix.
        let deliveryProbe = StopDelivery(delivery: delivery)
        switch effect {
        case .fence:
            try await deliveryProbe.send { _ = await app.interruptRestart() }
            try #require(await app.state == (applied ? .stopping : .running))
            try #require(try files.load()?.manuallyStopped == false)

        case .confirm:
            let request = try #require(await app.interruptRestart())
            let accepted = try files.recordStops([saved])
            try await deliveryProbe.send { await app.acknowledgeStop(request, persisted: accepted) }
            try #require(await app.observe().prior?.manuallyStopped == applied)
            try #require(try files.load()?.manuallyStopped == true)

        case .retain:
            try await deliveryProbe.send {
                let fault = try WriteInterruption(restartHistoryIn: home, service: "app")
                let error = try await #require(throws: Problem.self) { try await app.apply(.stop) }
                try fault.remove()
                try #require(fault.observed(error.description))
                await #expect(throws: Problem.self) { try await app.checkAdmission(for: .start) }
            }
            try #require(await app.state == (applied ? .failed : .running))
            try #require(try files.load()?.manuallyStopped == false)

        case .clear:
            let request = try #require(await app.interruptRestart())
            let accepted = try files.recordStops([saved])
            await app.acknowledgeStop(request, persisted: accepted)
            try await deliveryProbe.send { try await app.apply(.stop) }
            try #require(await app.state == (applied ? .stopped : .stopping))
            try #require(try files.interruptedStops().isEmpty == applied)
        }
        try trial.finish(.passed)

        if effect == .confirm && delivery == .after {
            let key = ReconciliationTarget.container(app.owner, saved.id)
            try #require(await daemon.discoverWork(.memory).contains(key))
            _ = await daemon.review(key)
            try #require(await app.state == .stopped)
            try #require(try files.interruptedStops().isEmpty)
        }
        for _ in 0..<2 {
            try await app.apply(.stop)
            try #require(await app.state == .stopped)
            try #require(await guest.code == 0)
            try #require(try files.load()?.manuallyStopped == true)
            try #require(try files.interruptedStops().isEmpty)
            try #require(await runtime.launchRequests == 1)
        }
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
        try await daemon.shutdown()
    }

    @Test func delayedAndForeignStopAcknowledgementsAreIgnored() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files()
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: spec)
        let stale = try #require(await app.interruptRestart())
        let latest = try #require(await app.interruptRestart())
        let accepted = try files.recordStops([latest.record])

        await app.acknowledgeStop(stale, persisted: accepted)
        await app.acknowledgeStop(
            latest,
            persisted: SavedStops(group: accepted.group, members: [ContainerID()])
        )
        #expect(try await app.observe().prior?.manuallyStopped == false)
        await #expect(throws: Problem.self) { _ = try await app.execute(["true"], mode: .detached) }
        await app.acknowledgeStop(latest, persisted: accepted)
        #expect(try await app.observe().prior?.manuallyStopped == true)
        try await app.apply(.stop)
        try await app.apply(.start)
        await app.acknowledgeStop(latest, persisted: accepted)
        #expect(await app.state == .running)
        #expect(try await app.observe().prior?.manuallyStopped == false)
        try await app.shutdown()
    }

    @Test func stopCommittedBetweenEvidenceAndDecisionCannotBeOverwritten() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try files()
        let app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: spec)
        try await app.apply(.stop)
        let prior = try #require(try files.load())
        let targets = [prior.service: prior.id]
        let request = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            restarting: targets,
            localTargets: targets
        )
        let attempt = UUID()
        try files.recordLaunch(prior.id, request: request.id, attempt: attempt)
        try files.recordStops([prior])

        #expect(throws: Problem.self) {
            try files.decide(
                request.id,
                activating: [prior],
                leases: [:],
                declaration: nil,
                restartAttempts: [prior.id: attempt]
            )
        }
        #expect(try files.load()?.manuallyStopped == true)
        #expect(try files.restartIntent(prior.id) == nil)
        #expect(try files.interruptedStops() == [prior.id])
        #expect(try !files.committed(request.id))
        try await app.shutdown()
    }


    @Test func permitExpiresOnReleaseAndCannotBeTransferred() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let app = try Controller(files: files(), runtime: runtime)
        let peer = try Controller(files: files("peer"), runtime: runtime)
        let stale = try await Controller.withMutations([app]) { slots in try slots.permit(for: app) }
        let change = try Change(.up, current: await app.observe(), resolved: await runtime.resolve(spec))
        let item = Work(controller: app, change: change, permit: stale)

        try await Controller.withMutations([peer, app]) { slots in
            let foreign = Work(controller: app, change: change, permit: try slots.permit(for: peer))
            let valid = Work(controller: app, change: change, permit: try slots.permit(for: app))
            try await app.validate(valid)
            await #expect(throws: Problem.self) { try await app.validate(foreign) }
            await #expect(throws: Problem.self) { try await app.validate(item) }
        }
        await #expect(throws: Problem.self) {
            _ = try await ProjectResources.submit([item], networks: runtime.networks)
        }
        await #expect(throws: Problem.self) { try await Controller.withMutations([app, app]) { _ in } }
        await #expect(throws: Problem.self) {
            try await Controller.withMutations([app, peer]) { _ in throw Problem("Interrupted") }
        }
        #expect(await runtime.launchRequests == 0)
        #expect(try files().load() == nil)
        try await Controller.withMutations([peer, app]) { _ in }
    }

    @Test func aPermitDispatchesOnceAndReleasesAfterFailure() throws {
        var slot = MutationSlot()
        guard let permit = slot.claim() else { throw Problem("Missing initial permit") }
        try slot.dispatch(permit)
        #expect(throws: Problem.self) { try slot.dispatch(permit) }
        slot.release(permit)
        guard let next = slot.claim() else { throw Problem("Mutation slot was not released") }
        #expect(throws: Problem.self) { try slot.dispatch(permit) }
        try slot.dispatch(next)
        slot.release(next)
    }

    @Test func suspendedStartupLeavesObservationsAvailableAndCommandsSerialized() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let controller = try Controller(files: files(), runtime: runtime)
        await runtime.pauseNextLaunch()
        let start = Task { try await controller.apply(.up, spec: spec) }
        try await runtime.waitForLaunch()
        let stop = Task { try await controller.apply(.stop) }

        #expect(await controller.status.state == .starting)
        #expect(await controller.interfaceSnapshot == nil)
        await #expect(throws: Problem.self) { _ = try await controller.openLogs() }
        await #expect(throws: Problem.self) { _ = try await controller.execute(["true"], mode: .detached) }
        #expect(await runtime.launchRequests == 1)

        await runtime.resumeLaunch()
        try await start.value
        try await stop.value
        #expect(await controller.status.state == .stopped)
        #expect(try files().load()?.manuallyStopped == true)
        try await controller.shutdown()
    }


    @Test func foregroundCutRetainsTheRemainingOwners() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/foregroundSubset"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        let specs = ["app": spec, "z": spec]
        _ = try await workspace.run(.up, specs: specs, selected: [])
        let app = try await workspace.existing("app")
        let retiring = try await workspace.existing("z")
        let pinned = await workspace.attachedTargets(["app": app.identity, "z": retiring.identity])
        try #require(pinned.count == 2)
        _ = try await workspace.run(.down, selected: ["z"])
        _ = try await workspace.run(.up, specs: specs, selected: ["z"])
        let replacement = try await workspace.existing("z")
        try #require(retiring !== replacement)
        try await daemon.stopRemainingOwners(in: workspace, original: pinned)
        try #require(await app.state == .stopped)
        try #require(await replacement.state == .running)
        try #require(try files().load()?.manuallyStopped == true)
        try #require(try files("z").load()?.manuallyStopped == false)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func oldReferenceCannotOperateTheReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        let specs = ["app": spec]
        _ = try await workspace.run(.up, specs: specs, selected: [])
        let old = try await workspace.existing("app")
        let id = await old.containerID
        let identity = await old.status.identity
        let pinned = await workspace.attachedTargets(["app": identity])
        try #require(pinned["app"]?.container == id)
        _ = try await workspace.run(.down, selected: [])
        _ = try await workspace.run(.up, specs: specs, selected: [])
        let current = try await workspace.existing("app")

        #expect(old !== current)
        #expect(await old.isRetired)
        #expect(await current.containerID != id)
        #expect(await current.status.identity != identity)
        await #expect(throws: Problem.self) { try await old.apply(.up, spec: spec) }
        try await old.apply(.stop)
        try await old.apply(.down)
        let selection = LogSelection(
            workspace: workspace,
            services: ["app"],
            matching: ["app": identity],
            attached: true
        )
        // Resume the original foreground survey without a readable project ticket.
        try await #require(throws: StopSuperseded.self) {
            try await workspace.interruptRestart(["app"], matching: pinned)
        }
        try #require(try files().load()?.manuallyStopped == false)
        try await daemon.stopAttached(selection, identities: ["app": identity])
        #expect(await current.state == .running)
        #expect(try files().load()?.id == (await current.containerID))
        try await daemon.shutdown()
    }
}


struct ControllerViewTests {
    enum Evidence: CaseIterable {
        case matching, pending, stopping, closing, manual, missingDisk, replacedDisk
        case missingGuest, staleAttempt, missingPublication, withdrawn, expiredBinding, foreignLease
    }

    @Test(arguments: Evidence.allCases)
    func runningRequiresCoherentEvidence(_ evidence: Evidence) async throws {
        let binding = offlineBinding()
        let owner = binding.lease.owner
        let execution = try await observedExecution(binding)
        let generation = try #require(execution.live?.generation)
        let record = Record(
            id: evidence == .replacedDisk ? ContainerID() : generation.container,
            service: owner.service,
            boot: BootConfig(spec: Spec(image: "app", command: ["run"]), digest: "test", arguments: ["run"]),
            manuallyStopped: evidence == .manual,
            pendingCreation: nil
        )
        let publication: ActivationLifecycle.Outcome? =
            switch evidence {
            case .pending: .pending
            case .missingPublication: nil
            case .withdrawn: .rolledBack
            default: .published
            }

        let view = ControllerView(
            owner: owner,
            phase: .running,
            storage: evidence == .missingDisk ? .absent : .available(record),
            execution: evidence == .missingGuest ? nil : execution,
            activation: evidence == .staleAttempt
                ? VMGeneration(container: record.id, attempt: UUID()) : generation,
            publication: publication,
            lease: evidence == .foreignLease ? offlineBinding().lease : binding.lease,
            binding: evidence == .expiredBinding ? NetworkBinding(binding.lease) : binding,
            stop: evidence == .stopping ? .interrupting : .none,
            closing: evidence == .closing
        )

        switch evidence {
        case .matching:
            #expect(view.state == .running && view.canReadLogs)
            #expect(view.interfaces?.0 == generation.attempt)
        case .pending: #expect(view.state == .starting && !view.canReadLogs)
        case .stopping, .closing: #expect(view.state == .stopping)
        case .manual, .missingDisk, .replacedDisk, .missingGuest, .staleAttempt,
            .missingPublication, .withdrawn, .expiredBinding, .foreignLease:
            #expect(view.state == .failed && !view.canReadLogs)
        }
        if evidence != .matching { #expect(view.interfaces == nil) }
    }
}
