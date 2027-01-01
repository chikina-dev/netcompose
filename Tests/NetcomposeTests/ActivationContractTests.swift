import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import TestSupport
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = ActivationVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery

struct ActivationContractTests {
    @Test func exploreEveryDeclaredEdge() throws {
        try Scope.verifyExploration(
            from: [.staged],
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
                case .deny:
                    do { try state.apply(step.input) } catch is Problem { return state }
                    throw Problem("Unexpected activation permission")
                case .allow:
                    try state.apply(step.input)
                case .write(let expected, let next):
                    guard case .perform(let effect) = state.decide(step.input), effect == expected
                    else { throw Problem("Wrong activation effect") }
                    var probe = EffectProbe(effect, delivery: step.outcome)
                    do {
                        try probe.perform(effect) { try state.apply(step.input) }
                        guard state == next else { throw Problem("Wrong activation result") }
                    } catch is EffectProbe<Effect>.Interrupted {}
                    guard probe.reached else { throw Problem("Missing activation effect") }
                }
                return state
            }
        )
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func interruptionRetainsTheDecisionOwner(_ effect: Effect, _ delivery: Delivery) async throws
    {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let fixture = try await LaunchFixture(home: home)
        let commits = effect == .adopt || effect == .expose
        let applied = delivery != .before
        if effect != .hold || applied { await fixture.hold() }
        if commits {
            try await fixture.commit()
            if effect == .expose || applied { try await fixture.adopt() }
            if effect == .expose && applied { try await fixture.publish() }
        } else if effect == .finishRollback || (effect == .withdraw && applied) {
            await fixture.vm.rejectStop(true)
            await #expect(throws: Problem.self) { try await fixture.withdraw() }
            await fixture.vm.rejectStop(false)
            if effect == .finishRollback && applied { try await fixture.withdraw() }
        }

        let visible = effect == .expose && applied
        let removed = effect == .finishRollback && applied
        try #require(fixture.gate.outcome == (visible ? .published : removed ? .rolledBack : .pending))
        try #require(try fixture.files.committed(fixture.id) == commits)
        try #require(await fixture.vm.code == (removed ? 0 : nil))
        if !visible { await #expect(throws: Problem.self) { _ = try await fixture.app.openLogs() } }
        try trial.finish(.passed)

        if effect == .hold && !applied { await fixture.hold() }
        for _ in 0..<2 {
            if commits {
                try await fixture.adopt()
                try await fixture.publish()
                try #require(fixture.gate.outcome == .published)
                try #require(await fixture.app.state == .running)
                try #require(await fixture.app.rollbackLaunch(fixture.id).isEmpty)
                try #require(await fixture.vm.code == nil)
            } else {
                try await fixture.withdraw()
                try #require(fixture.gate.outcome == .rolledBack)
                try #require(await fixture.vm.code == 0)
            }
            try #require(await fixture.runtime.launchRequests == 2)
        }
        try fixture.files.simulateCompletion(fixture.id)
        try await fixture.app.shutdown()
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }


    @Test func missingDecisionCannotBeInterpretedAsAnAbort() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await LaunchFixture(home: home)
        await fixture.hold()
        try fixture.files.simulateCompletion(fixture.id)

        await #expect(throws: UnknownDecision.self) { try await fixture.withdraw() }
        #expect(await !fixture.app.rollbackLaunch(fixture.id).isEmpty)
        #expect(fixture.gate.outcome == .pending)
        #expect(await fixture.vm.code == nil)
        let failure = try await #require(throws: Problem.self) { try await fixture.app.shutdown() }
        try #require(failure.description.contains(UnknownDecision(transaction: fixture.id).description))
        try #require(await fixture.vm.code != nil)
        try #require(fixture.gate.outcome == .pending)
    }

    @Test func replacingStorageAfterCommitBlocksPublicationUntilTheSameDiskReturns() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await LaunchFixture(home: home)
        try await fixture.commit()
        await fixture.hold()
        try await fixture.adopt()
        let disk = fixture.vm.disk
        let saved = home.appendingPathComponent("original")
        try FileManager.default.moveItem(at: disk, to: saved)
        try Data("foreign".utf8).write(to: disk)
        await #expect(throws: Problem.self) { try await fixture.publish() }
        #expect(fixture.gate.outcome == .pending)
        #expect(try fixture.files.activationDecision(fixture.id) == .committed)
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: saved, to: disk)
        try await fixture.publish()
        #expect(fixture.gate.isPublished)
        #expect(await fixture.runtime.launchRequests == 2)
        try await fixture.app.shutdown()
    }


    @Test func aConfirmedCommitCannotAuthorizeRollbackWhileItsReplyIsMissing() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await LaunchFixture(home: home)
        try await fixture.commit()
        await fixture.hold()
        #expect(await !fixture.app.rollbackLaunch(fixture.id).isEmpty)
        #expect(await fixture.vm.code == nil)
        #expect(await fixture.app.state == .starting)
        try await fixture.adopt()
        try await fixture.publish()
        #expect(fixture.gate.isPublished)
        try await fixture.app.shutdown()
    }
}


struct LaunchFixture {
    let files: ContainerFiles
    let runtime = FakeRuntime()
    let app: Controller
    let change: NetworkChange
    let work: [Work]
    let disk: DiskObservation
    let batch: BatchPublication
    let gate: LaunchPublication
    let vm: FakeGuest
    var id: TransactionID { change.id }

    init(home: URL) async throws {
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        app = try Controller(files: files, runtime: runtime)
        try await app.apply(.up, spec: Spec(image: "app", command: ["run"]))
        try await app.apply(.stop)
        let saved = try files.load()
        guard let saved else { throw Problem("Missing fixture disk") }
        change = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: ["app": saved.id]
        )
        let start = try Change(.start, current: await app.observe())
        batch = BatchPublication(transaction: change.id)
        gate = LaunchPublication(batch)
        let staged = try await app.stageWithDisk(start, gate: gate)
        work = staged.work
        disk = staged.disk
        guard let guest = await runtime.current else { throw Problem("Missing fixture guest") }
        vm = guest
    }

    func hold() async { await batch.holdUndecided(work, started: work) }
    func commit() async throws { try await files.commitStaged(id, started: work, leases: [:]) }
    func adopt() async throws { try await app.settleActivation(id, committed: true) }
    func withdraw() async throws { try await app.settleActivation(id, committed: false) }

    func publish() async throws {
        let confirmed = try Reconciler.localCommit(change, storage: files)
        try await Controller.publishRecovered(
            confirmed,
            among: [app],
            networks: runtime.networks
        )
        try await app.confirmDecision(
            transaction: id,
            confirmation: confirmed,
            removing: nil,
            foreground: nil
        )
    }
}


/// Drop a live NIC after the real network operation has succeeded. The
/// operation reply itself is unchanged, so trusting that reply would publish.
actor PublicationPeer: NetworkService {
    private let manager = FakeRuntime().networks
    private var fault: (Action, Owner)?
    private(set) var removed: NetworkBinding?

    func interrupt(_ action: Action, owner: Owner) { fault = (action, owner) }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let result = try await manager.perform(command)
        guard let (action, owner) = fault else { return result }
        switch (action, command) {
        case (.up, .commit): break
        case (.restart, .activate(let binding)) where binding.lease.owner == owner: break
        default: return result
        }
        fault = nil
        let current = try await manager.perform(.inspect)
        guard let binding = current.bindings[owner] else { throw Problem("No NIC to interrupt") }
        try await manager.perform(.detach(binding))
        removed = binding
        return result
    }

    func restore(_ binding: NetworkBinding) async throws {
        try await manager.perform(.attach(binding))
        try await manager.perform(.activate(binding))
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func upRequiresAllNewParticipantsEvenOnRecovery(exitBeforeRecovery: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["existing": offline], selected: [])
        let existing = try await project.existing("existing")
        let affected = Owner(project: "demo", service: "z")
        await peer.interrupt(.up, owner: affected)
        let specs = ["existing": offline, "a": offline, "z": connected]
        await #expect(throws: RecoveryPending.self) {
            _ = try await project.run(.up, specs: specs, selected: [])
        }

        let a = try await project.existing("a")
        let z = try await project.existing("z")
        let files = try ContainerFiles(home: home, project: "demo", service: "a")
        let operation = try #require(try files.pendingOperation())
        try #require(operation.committed)
        let original = try #require(await peer.removed)

        // Even an otherwise valid receipt and one matching participant are insufficient.
        let confirmed = try #require(
            try await Reconciler.reconcile(
                project: "demo",
                snapshot: peer.perform(.inspect),
                storage: files,
                networks: peer,
                expectedCommit: operation.change.id
            )
        )
        await #expect(throws: Problem.self) {
            try await Controller.publishRecovered(confirmed, among: [a], networks: peer)
        }
        await #expect(throws: Problem.self) {
            try await project.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        }
        #expect(await existing.state == .running)
        #expect(await a.state == .starting)
        #expect(await z.state == .starting)
        await #expect(throws: Problem.self) { _ = try await a.execute(["true"], mode: .detached) }
        await #expect(throws: Problem.self) { _ = try await a.openLogs() }

        if exitBeforeRecovery {
            let guest = try #require(await runtime.guests[affected])
            await guest.exit(0)
            let limit = ContinuousClock.now + .seconds(4)
            while await z.state != .exited {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
        } else {
            try await peer.restore(original)
        }
        try await project.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        #expect(try files.pendingOperations().isEmpty)
        #expect(await a.state == .running)
        #expect(await z.state == (exitBeforeRecovery ? .exited : .running))
        #expect(await runtime.launchRequests == 3)
        try await daemon.shutdown()
    }

    @Test func exitWriteDuringPublicationIsRetriedBeforeExposure() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/exitHandoff -> publish only after history is durable"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        let affected = Owner(project: "demo", service: "z")
        await peer.interrupt(.up, owner: affected)
        try await #require(throws: RecoveryPending.self) {
            _ = try await project.run(.up, specs: ["a": offline, "z": connected], selected: [])
        }
        let files = try ContainerFiles(home: home, project: "demo", service: "z")
        let guest = try #require(await runtime.guests[affected])
        let a = try await project.existing("a")
        let z = try await project.existing("z")
        let fault = try WriteInterruption(restartHistoryIn: home, service: "z")
        await guest.exit(7)
        let limit = ContinuousClock.now + .seconds(5)
        while !fault.observed(await z.failure ?? "") {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }

        let before = await daemon.handle(request(.status))
        try #require(before.stdout.contains("z\tstarting\t-"))
        try await #require(throws: (any Error).self) {
            try await project.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        }
        try #require(try files.pendingOperation()?.committed == true)
        try fault.remove()
        var scans = 0
        let crossing = try await project.publications.read {
            scans += 1
            let first = await a.status
            if scans == 1 {
                try #require(first.state == .starting && first.lastExit == nil)
                for _ in 1...2 {
                    try await project.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
                }
            }
            return [first, await z.status]
        }
        try #require(scans == 2)
        try #require(crossing.map(\.state) == [.running, .exited])
        try #require(crossing.map(\.lastExit) == [nil, 7])
        let after = await daemon.handle(request(.status))
        try #require(after.stdout.contains("a\trunning\t-"))
        try #require(after.stdout.contains("z\texited\t7"))
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func automaticRestartCannotInheritAnOpenPortGate() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        let spec = Spec(image: image, command: ["run"], restart: .onFailure(1), networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let app = try await project.existing("app")
        let original = try #require(await runtime.current)
        await peer.interrupt(.restart, owner: app.owner)
        await original.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let limit = ContinuousClock.now + .seconds(5)
        while await app.state != .failed {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }

        let gates = await runtime.gates
        try #require(gates.count == 2)
        #expect(gates[0] !== gates[1])
        #expect(gates[0].isPublished)
        #expect(!gates[1].isPublished)
        #expect(await runtime.current?.code != nil)
        #expect(await !app.status.restartPending)
        try await daemon.shutdown()
    }


    @Test func retainingARestartedGuestDoesNotPublishItsPeers() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "z": connected], selected: [])
        let a = try await project.existing("a")
        let z = try await project.existing("z")
        await peer.interrupt(.restart, owner: z.owner)
        await #expect(throws: RecoveryPending.self) { _ = try await project.run(.restart, selected: []) }

        #expect(await a.state == .running)
        #expect(await z.state == .starting)
        let original = try #require(await peer.removed)
        try await peer.restore(original)
        let files = try ContainerFiles(home: home, project: "demo", service: "z")
        try await project.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        #expect(await z.state == .running)
        #expect(await runtime.launchRequests == 4)
        try await daemon.shutdown()
    }
}


extension Controller {
    nonisolated func stageLaunch(
        _ change: Change,
        gate: LaunchPublication,
        reservation: Lease? = nil
    ) async throws -> [Work] {
        try await stageWithDisk(change, gate: gate, reservation: reservation).work
    }

    nonisolated func stageWithDisk(
        _ change: Change,
        gate: LaunchPublication,
        reservation: Lease? = nil
    ) async throws -> (work: [Work], disk: DiskObservation) {
        try await Controller.withMutations([self]) { slots in
            let permit = try slots.permit(for: self)
            let item = Work(controller: self, change: change, permit: permit)
            if change.stopBeforeStart { try await self.stopForRestart(gate.transaction, using: permit) }
            let allocation: Lease?
            if let reservation {
                allocation = reservation
            } else {
                guard change.reservation?.isEmpty != false else { throw Problem("Missing fixture lease") }
                allocation = change.reservation.map { _ in
                    Lease(instance: InstanceID(), owner: change.owner, links: [], requests: [])
                }
            }
            try await self.enroll(item, allocation: allocation, publication: gate, waitingFor: StopBlockers())
            let demand: DiskDeclaration =
                change.steps.contains(.prepare) ? .materialize : change.action == .up ? .checkpoint : .verify
            let disk = try await DiskResource.apply(
                demand,
                to: item,
                transaction: gate.transaction,
                gate: gate
            )
            guard let diskID = await self.containerID else { throw Problem("Missing fixture disk") }
            let target = CandidateMember(self.owner.service, diskID)
            let launch = CandidateLaunch(item)
            // These legacy operations have no candidate assignment.
            let allocationWriter = CandidateWriter(
                .allocation(gate.transaction, target),
                generation: nil,
                launch: launch
            )
            let vmWriter = CandidateWriter(
                .container(gate.transaction, target),
                generation: nil,
                launch: launch
            )
            let attachment = try await self.observeAttachment(allocationWriter, using: permit)
            try await self.dispatchMember(vmWriter, attachment: attachment, using: permit)
            return ([item], disk)
        }
    }
}


extension ContainerFiles {
    /// These scenarios intentionally release the first slot before the decision.
    func commitStaged(_ id: TransactionID, started: [Work], leases: [Owner: Lease]) async throws {
        try await Controller.withMutations(started.map(\.controller)) { slots in
            // These fixtures stage legacy transactions without a candidate
            // journal. Supply their verified generations to the storage fixture.
            var launches = [ProjectDecision.Launch]()
            for item in started {
                let launch = try await item.controller.activationRecord(
                    for: id,
                    using: slots.permit(for: item.controller)
                )
                launches.append(launch)
            }
            try decide(
                id,
                activating: launches.map(\.record),
                leases: leases,
                declaration: nil,
                restoredHistory: Dictionary(
                    uniqueKeysWithValues: launches.map { ($0.record.id, $0.restored) }
                )
                .compactMapValues { $0 },
                restartAttempts: Dictionary(
                    uniqueKeysWithValues: launches.map { ($0.record.id, $0.restartAttempt) }
                )
                .compactMapValues { $0 },
                generations: Dictionary(uniqueKeysWithValues: launches.map { ($0.record.id, $0.generation) })
            )
        }
    }
}


extension Controller {
    func rollbackLaunch(_ transaction: TransactionID) async -> [String] {
        do {
            guard activationStatus(transaction) != .absent else { return [] }
            let repair = MemberSettlement(inherited: self, id: transaction, replacing: false)
            let result = try await repair.converge()
            return result.failure.map { [$0] } ?? []
        } catch { return [String(describing: error)] }
    }
}
