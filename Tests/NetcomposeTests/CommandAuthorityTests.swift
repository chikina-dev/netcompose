import Domain
import Foundation
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

@Test func receivingACommandDoesNotAuthorizeExecution() throws {
    let trial = try Evidence.Trial(["compiler/commandRegistry"])
    let header = """
        import Domain
        import Foundation
        import Lifecycle
        import NetworkAPI
        @testable import Orchestrator

        extension CommandRegistry {
            func inspect(_ input: RequestIntake, _ enrollment: Enrollment, _ selection: RequestSelection,
                         _ receipt: DecisionRegistration, _ pending: WithdrawalIntake,
                         _ decisions: DecisionIntake, _ owner: RemoteAbort, _ observation: OperationInbox.Subscription) async throws {
        """
    try checkCompilation(
        header + """

                _ = try register(input, restartInFlight: false, canPinStop: true)
                let selected = try plan(selection)
                _ = try interruption(selected, for: [], active: [:])
                let acceptance: DecisionRegistration = try pending.accept(owner, through: decisions)
                _ = acceptance.key
                _ = receipt.key.transaction
                _ = await observation.read()
            }
            }
            """
    )
    try checkCompilation(
        header + """

                _ = selection.store
                _ = selection.clock
                _ = selection.scope
                _ = selection.operation
                _ = selection.fence
                _ = selection.acceptStop
                _ = selection.admit
                _ = enrollment.beginRecovery
                _ = enrollment.grant
                _ = enrollment.finishRecovery
                _ = runtime
                _ = catalog
                _ = store
                _ = launches
                _ = resumeRetirements
                _ = decisionDelivery
                _ = self.permit
                _ = self.issue
                _ = observation.journal
                _ = receipt.take
                _ = receipt.closeDecision
                _ = pending.dispatch
                _ = pending.beginDelivery
                _ = pending.scope
                _ = WithdrawalConfirmation(receipt.key)
            }}
            """,
        rejecting: [
            "has no member 'store'", "has no member 'clock'", "'scope' is inaccessible",
            "has no member 'operation'", "has no member 'fence'",
            "has no member 'acceptStop'", "has no member 'admit'",
            "has no member 'beginRecovery'", "has no member 'grant'", "has no member 'finishRecovery'",
            "cannot find 'runtime' in scope", "cannot find 'catalog' in scope",
            "cannot find 'store' in scope", "cannot find 'launches' in scope",
            "cannot find 'resumeRetirements' in scope", "cannot find 'decisionDelivery' in scope",
            "has no member 'permit'", "has no member 'issue'", "has no member 'journal'",
            "'take' is inaccessible", "has no member 'closeDecision'",
            "has no member 'dispatch'", "has no member 'beginDelivery'", "'scope' is inaccessible",
            "'WithdrawalConfirmation' initializer is inaccessible",
        ]
    )
    try trial.finish(.passed)
}


@Test func recoveryCannotIssueItsOwnRetry() throws {
    let trial = try Evidence.Trial(["compiler/recoveryOrigin"])
    let head = """
        import Domain
        import Foundation
        import NetworkAPI
        @_spi(Orchestration) @testable import Lifecycle
        extension Controller {
            func review(_ id: TransactionID, _ state: NetworkSnapshot) async throws {
        """
    try checkCompilation(
        head + """

                try await Reconciler.drainAbort(matching: id, storage: journal, networks: networkService)
            }}
            """
    )
    try checkCompilation(
        head + """

                let received = try await NetworkInspection(inspecting: networkService)
                received.snapshot.transactions[id] = nil
                _ = RetryOverride(project: journal.project)
                _ = AbortCompletion(project: journal.project, id: id)
                _ = ReleaseCompletion(project: journal.project, release: SubnetRelease(id: id, owner: nil))
                _ = OperationCompletion(project: journal.project, id: id, committed: true)
                try await Reconciler.reconcile(project: journal.project, snapshot: state, storage: journal, networks: networkService, automatic: false)
                try await Reconciler.drainAbort(storage: journal, networks: networkService)
                _ = Reconciler.releaseSubnets
                _ = Reconciler.resolveNetwork
            }}
            """,
        rejecting: [
            "'snapshot' is a 'let' constant",
            "'AbortCompletion' initializer is inaccessible",
            "'ReleaseCompletion' initializer is inaccessible",
            "'OperationCompletion' initializer is inaccessible",
            "'RetryOverride' initializer is inaccessible", "has no member 'reconcile'",
            "missing argument for parameter 'matching'", "'releaseSubnets' is inaccessible",
            "'resolveNetwork' is inaccessible",
        ]
    )
    try trial.finish(.passed)
}


@Test func resourceDecisionsReadOnlyTheirOwnObservations() throws {
    let trial = try Evidence.Trial(["compiler/resourceDecisions"])
    let head = """
        import Domain
        import Foundation
        @testable import Lifecycle
        @testable import Orchestrator
        func decide(_ independent: IndependentStep, _ launch: IndependentLaunch,
                    _ deadline: ContainerDeadlines, _ current: MemberFacts,
                    _ id: ContainerID, _ now: ContinuousClock.Instant) async throws {
        """
    try checkCompilation(
        head + """

                _ = StopDecision.required(phase: .running, exitPending: true)
                _ = independent.resource
                _ = try await launch.nextProposal()
                _ = deadline.next
                _ = deadline.restart(for: id, at: now)
                _ = current.proposal
            }
            """
    )
    try checkCompilation(
        head + """

                _ = StopDecision.retire.resident
                _ = independent.dispatch
                _ = independent.member
                _ = launch.owner
                _ = launch.member
                _ = deadline.retryRelease
                _ = deadline.deliverRestart
                _ = current.stopReplacement
                _ = current.controller
            }
            """,
        rejecting: [
            "has no member 'resident'", "has no member 'dispatch'", "has no member 'member'",
            "'owner' is inaccessible",
            "has no member 'retryRelease'", "has no member 'deliverRestart'",
            "has no member 'stopReplacement'", "has no member 'controller'",
        ]
    )
    try trial.finish(.passed)
}


@Test func resourceDecisionsCanBeRebuiltFromValues() throws {
    let trial = try Evidence.Trial(["boundary/constructed/authority/ownerChoices"])
    let phases: [(ControllerLifecycle.Phase.Kind, StopDecision, StopDecision)] = [
        (.absent, .absent, .saveExit), (.creating, .absent, .saveExit),
        (.created, .absent, .saveExit), (.reserved, .awaitingDispatch, .awaitingDispatch),
        (.launching, .awaitingDispatch, .awaitingDispatch), (.running, .retire, .retire),
        (.stopping, .retire, .retire), (.stopped, .absent, .saveExit),
        (.exited, .absent, .saveExit), (.removing, .absent, .saveExit),
        (.failed, .reobserve, .reobserve),
    ]
    for (phase, idle, pending) in phases {
        try #require(StopDecision.required(phase: phase, exitPending: false) == idle)
        try #require(StopDecision.required(phase: phase, exitPending: true) == pending)
    }

    let lease = UUID()
    let prior = UUID()
    try #require(IndependentStep.required(held: nil, checked: nil) == .acquire)
    try #require(IndependentStep.required(held: nil, checked: prior) == .acquire)
    try #require(IndependentStep.required(held: lease, checked: nil) == .verify(lease))
    try #require(IndependentStep.required(held: lease, checked: prior) == .verify(lease))
    try #require(IndependentStep.required(held: lease, checked: lease) == .launch(lease))
    try #require(IndependentStep.release(lease).resource == .allocation)

    let target = ContainerID()
    let successor = ContainerID()
    let now = ContinuousClock.now
    let instants: [ContinuousClock.Instant?] = [nil, now - .seconds(1), now, now + .seconds(1)]
    let attempt = UUID()
    var observations = 0
    for launch in instants {
        for exit in instants {
            for retry in instants {
                for restart in instants {
                    let wakeup = restart.map {
                        Restart.Wakeup(container: target, deadline: $0, event: .save(attempt))
                    }
                    let facts = ContainerDeadlines(
                        launch: launch,
                        exitReturn: exit,
                        retryReturn: retry,
                        restart: wakeup
                    )
                    let sorted = [launch, exit, retry, restart].compactMap { $0 }.sorted()
                    try #require(facts.next == sorted.first)
                    let expected: ContainerDeadlines.Allocation?
                    if let exit, exit <= now {
                        expected = .exit
                    } else if let retry, retry <= now {
                        expected = .retry
                    } else {
                        expected = nil
                    }
                    try #require(facts.allocation(at: now) == expected)
                    let event: Restart.Wakeup.Event? =
                        (restart.map { $0 <= now } == true) ? .save(attempt) : nil
                    try #require(facts.restart(for: target, at: now) == event)
                    try #require(facts.restart(for: successor, at: now) == nil)
                    observations += 1
                }
            }
        }
    }
    try #require(observations == 256)
    try trial.finish(.passed)
}
