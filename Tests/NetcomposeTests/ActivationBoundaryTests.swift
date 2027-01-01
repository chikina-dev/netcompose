import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.serialized, .timeLimit(.minutes(1)))
struct ActivationBoundaryTests {
    @Test(arguments: ActivationBoundary.allCases)
    func activationHandoff(_ scenario: ActivationBoundary) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        let test = LifecycleRegressionTests()
        defer { try? FileManager.default.removeItem(at: test.home) }
        switch scenario {
        case .projectReplaced, .serviceReplaced, .dependencyReplaced, .unrelatedService, .closed:
            try verifyReply(scenario)
        case .expiredMutation, .missingReceipt, .missingDecision, .delayedHold:
            try await verifyWithdrawal(scenario, home: test.home)
        case .lateReply, .rejectedRetirement, .independentRetry, .acceptedReply:
            try await test.lateReply(scenario)
        case .discoverCommit, .discoverAbort:
            try await test.discoverDecision(committed: scenario == .discoverCommit)
        case .busyProject, .failedReservation, .duplicateNotice, .conflictingReceipt:
            try await test.confirmOnce(scenario)
        }
        try trial.finish(.passed)
    }

    private func verifyReply(_ scenario: ActivationBoundary) throws {
        let owner = Owner(project: "demo", service: "app")
        let spec = Spec(image: "app", command: ["run"], dependsOn: ["db"])
        let record = Record(
            id: ContainerID(),
            service: owner.service,
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: nil
        )
        var id = ProjectID()
        var assigned = ["app": record.id, "db": ContainerID()]
        let scope = LaunchScope()
        let before = ProjectMembership(id: id, assigned: assigned)
        let proof = try scope.admit(
            record,
            for: owner,
            in: before,
            creating: nil,
            command: nil,
            reserving: {}
        )
        switch scenario {
        case .projectReplaced: id = ProjectID()
        case .serviceReplaced: assigned["app"] = ContainerID()
        case .dependencyReplaced: assigned["db"] = ContainerID()
        case .unrelatedService: assigned["other"] = ContainerID()
        case .closed: scope.close()
        default: throw Problem("Unexpected reply scenario")
        }
        let after = ProjectMembership(id: id, assigned: assigned)
        if scenario == .unrelatedService {
            try scope.validateReply(proof, for: owner, in: after)
        } else {
            try #require(throws: (any Error).self) { try scope.validateReply(proof, for: owner, in: after) }
        }
    }

    private func verifyWithdrawal(_ scenario: ActivationBoundary, home: URL) async throws {
        let launch = try await LaunchFixture(home: home)
        await launch.hold()
        switch scenario {
        case .expiredMutation:
            let expired = try #require(launch.work.first?.permit)
            try await #require(throws: Problem.self) {
                try await launch.app.claimWithdrawal(launch.id, permit: expired)
            }
            try #require(await launch.vm.code == nil)
            try #require(launch.gate.outcome == .pending)
            try await launch.withdraw()
            try #require(launch.gate.outcome == .rolledBack)
        case .missingReceipt:
            try await launch.commit()
            try await launch.adopt()
            try await #require(throws: Problem.self) {
                try await launch.app.confirmDecision(
                    transaction: launch.id,
                    confirmation: nil,
                    removing: nil,
                    foreground: nil
                )
            }
            try #require(await launch.app.pendingTransaction == launch.id)
            try #require(launch.gate.outcome == .pending)
            try await launch.publish()
            try #require(launch.gate.isPublished)
        case .delayedHold:
            try await launch.commit()
            try await launch.adopt()
            try await launch.publish()
            try launch.files.simulateCompletion(launch.id)
            await launch.hold()
            try #require(await launch.app.pendingTransaction == nil)
            try await launch.app.apply(.stop)
            try await launch.app.apply(.start)
            let successor = try #require(await launch.runtime.current)
            let gate = try #require(await launch.runtime.gates.last)
            try #require(successor !== launch.vm && gate !== launch.gate)

            await launch.hold()
            try #require(await launch.app.rollbackLaunch(launch.id).isEmpty)
            try #require(await launch.app.pendingTransaction == nil)
            try #require(await launch.app.state == .running)
            try #require(await successor.code == nil)
            try #require(gate.isPublished)
        case .missingDecision:
            try launch.files.simulateCompletion(launch.id)
            try await #require(throws: UnknownDecision.self) {
                try await Reconciler.cancel(
                    WithdrawalSettlement(untracked: launch.change.id),
                    storage: launch.files,
                    networks: launch.runtime.networks
                )
            }
            try #require(await launch.vm.code == nil)
            try #require(launch.gate.outcome == .pending)
            // Shutdown can prove VM absence, but lacks the decision needed
            // to settle this generation's observed exit.
            let error = try await #require(throws: Problem.self) { try await launch.app.shutdown() }
            try #require(error.description.contains(UnknownDecision(transaction: launch.id).description))
            try #require(await launch.vm.code != nil)
            try #require(launch.gate.outcome == .pending)
            return
        default: throw Problem("Unexpected withdrawal scenario")
        }
        try await launch.app.shutdown()
    }
}


extension LifecycleRegressionTests {
    fileprivate func lateReply(_ scenario: ActivationBoundary) async throws {
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let disk = try #require(try app.load()?.id)
        let scope = await daemon.launches

        let request: Task<Output, Never>?
        if scenario == .independentRetry {
            let guest = try #require(await runtime.current)
            await runtime.pauseNextReply()
            await guest.exit(7)
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
            request = nil
        } else {
            try await send(.project(.stop, nil, []), to: daemon)
            await runtime.pauseNextReply()
            request = Task { await daemon.handle(fixture.request(.project(.start, nil, []))) }
        }
        try await runtime.waitForLaunch()
        let guest = try #require(await runtime.current)
        let gate = try #require(await runtime.gates.last)
        let pending = gate.outcome
        if scenario != .acceptedReply { scope.isolation["demo"] = .shared(Problem("Quarantined")) }
        if scenario == .rejectedRetirement { await guest.rejectStop(true) }
        await runtime.resumeLaunch()
        let response = await request?.value
        try await Controller.withMutations([member]) { _ in () }

        try #require(pending == .pending)
        try #require(try app.load()?.id == disk)
        try #require(await runtime.launchRequests == 2)
        if scenario == .acceptedReply {
            try #require(response?.code == 0 && gate.isPublished)
            try #require(await guest.code == nil)
        } else {
            try #require(response?.code != 0)
            try #require(!gate.isPublished)
            if scenario == .rejectedRetirement {
                try #require(await member.hasGuest)
                try #require(await member.obligations.contains(.withdraw))
                await guest.rejectStop(false)
            }
            scope.isolation["demo"] = nil
            try await send(.project(.stop, nil, []), to: daemon)
            try #require(await guest.code == 0)
            try #require(await !member.hasGuest)
            try #require(gate.outcome == .rolledBack)
        }
        try await daemon.shutdown()
    }

    fileprivate func discoverDecision(committed: Bool) async throws {
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let files = try app
        let id = try #require(try files.load()?.id)
        let change = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: ["app": id],
            participants: ["app"]
        )
        let batch = BatchPublication(transaction: change.id)
        let gate = LaunchPublication(batch)
        let work = try await member.stageLaunch(Change(.start, current: member.observe()), gate: gate)
        let guest = try #require(await runtime.current)
        if committed { try await files.commitStaged(change.id, started: work, leases: [:]) }
        await batch.holdUndecided(work, started: work)
        try #require(await member.pendingTransaction == change.id)
        try #require(gate.outcome == .pending)

        await daemon.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(30))
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations([change.id])

        try #require(await member.pendingTransaction == nil)
        try #require(try files.pendingOperations().isEmpty)
        try #require(gate.outcome == (committed ? .published : .rolledBack))
        try #require(await guest.code == (committed ? nil : 0))
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
    }
}


private actor CommitPeer: NetworkService {
    private let network = FakeRuntime().networks
    private var refuse = true
    private var conflicting: TransactionID?
    func conflict(_ id: TransactionID?) { conflicting = id }
    private(set) var commits = 0

    func allowCommit() { refuse = false }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .commit = command {
            commits += 1
            if refuse { throw Problem("Commit unavailable") }
        }
        var state = try await network.perform(command)
        if case .inspect = command, let conflicting {
            state.receipts[conflicting] = NetworkReceipt(project: "demo", projectID: nil, decision: .abort)
        }
        return state
    }
}


extension LifecycleRegressionTests {
    fileprivate func confirmOnce(_ scenario: ActivationBoundary) async throws {
        let clock = ManualClock()
        let peer = CommitPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let response = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(response.code == 2)
        let file = try app
        let operation = try #require(try file.pendingOperation())
        let id = operation.change.id
        let initial = try #require(await daemon.confirmations[id])
        let count = await peer.commits
        try await clock.waitForAlarm(in: .seconds(1))
        await peer.allowCommit()

        switch scenario {
        case .busyProject:
            try #require(await daemon.enter(.project("demo")))
            clock.advance(by: .seconds(1))
            try await waitFor("busy decision") { await daemon.waitingReviews.contains(initial.target) }
            try #require(await daemon.confirmations[id] == initial)
            try #require(await peer.commits == count)
            await daemon.leave(.project("demo"))

        case .failedReservation:
            try file.db.update { rows in
                try rows.execute(
                    """
                    CREATE TRIGGER interrupt_confirmation BEFORE INSERT ON records
                    WHEN NEW.namespace='operations'
                    AND json_type(CAST(NEW.value AS TEXT), '$.decisionAttempts') IS NOT NULL
                    BEGIN SELECT RAISE(ABORT, 'reservation unavailable'); END
                    """
                )
            }
            for _ in 0..<3 {
                clock.advance(by: .seconds(1))
                try await clock.waitForAlarm(in: .seconds(1))
                try #require(try file.pendingOperation()?.decisionAttempts?.started == 0)
                try #require(await peer.commits == count)
                try #require(await daemon.confirmations[id]?.stage == .first)
            }
            try file.db.update { try $0.execute("DROP TRIGGER interrupt_confirmation") }
            clock.advance(by: .seconds(1))

        case .conflictingReceipt:
            await peer.conflict(id)
            clock.advance(by: .seconds(1))
            try await clock.waitForAlarm(in: .seconds(3))
            try #require(try file.pendingOperation()?.decisionAttempts?.started == 0)
            try #require(await peer.commits == count)
            try #require(await runtime.gates.last?.outcome == .pending)
            await peer.conflict(nil)
            clock.advance(by: .seconds(3))

        case .duplicateNotice:
            await daemon.scheduleConfirmation(id, project: "demo")
            _ = await daemon.review(initial.target)
            try #require(await daemon.confirmations[id] == initial)
            try #require(await peer.commits == count)
            clock.advance(by: .seconds(1))

        default: throw Problem("Unexpected confirmation scenario")
        }
        try await daemon.waitForConfirmations([id])
        try #require(try file.pendingOperations().isEmpty)
        try #require(await peer.commits == count + 1)
        try #require(await runtime.launchRequests == 1)
        try #require(await runtime.gates.last?.isPublished == true)
        try await daemon.shutdown()
    }
}
