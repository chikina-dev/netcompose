import Domain
import Foundation
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct RecoveryKindTests {
    private let owner = Owner(project: "demo", service: "app")
    private let instance = InstanceID()

    @Test func shutdownModelIncludesEveryDurablePhase() {
        let phases = ShutdownHandoff.Phase.allCases.map(\.rawValue)
        #expect(Set(phases) == Set(RecoveryBoundary.ShutdownStep.allCases.map(\.rawValue)))
    }

    @Test func escalationPreservesTheMostSevereEvidence() {
        var evidence = RecoveryEvidence()
        var states: [RecoveryState] = []
        func observe(_ expected: RecoveryState) {
            let assessment = RecoveryPlanner.assess(evidence)
            #expect(assessment.state == expected)
            states.append(assessment.state)
        }

        observe(.healthy)
        evidence.remaining = ["pending"]
        observe(.pending)
        evidence.active = true
        observe(.recovering)
        evidence.blockers = ["blocked"]
        observe(.blocked)
        evidence.quarantine = "quarantined"
        observe(.quarantined)
        #expect(Set(states) == Set(RecoveryState.allCases))
    }

    @Test func failedGuestsNeedDurableAuthorityBeforeRetryingStop() throws {
        func plan(_ state: State, live: Bool, restart: RestartIntent? = nil) throws -> RecoveryAction {
            let observed = Observation(
                owner: owner,
                state: state,
                prior: nil,
                exit: nil,
                published: nil,
                hasGuest: live,
                links: nil,
                removing: false
            )
            return try RecoveryAction.plan(observed, restart: restart)
        }

        let actions = [
            try plan(.absent, live: false),
            try plan(.failed, live: false),
            try plan(.failed, live: true, restart: .requested(TransactionID())),
        ]
        #expect(actions == [.keep, .inspectStorage, .retryStop])
        #expect(Set(actions) == Set(RecoveryAction.allCases))
        #expect(throws: Problem.self) { try plan(.failed, live: true) }
    }


    @Test(arguments: RestartPolicy.examples(), [false, true])
    func recoveryHonorsDispatchEvidence(_ policy: RestartPolicy, manualStop: Bool) throws {
        let spec = Spec(image: "app", command: ["run"], restart: policy)
        let record = Record(
            id: ContainerID(),
            service: owner.service,
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: manualStop,
            pendingCreation: false
        )
        func plan(
            _ intent: RestartIntent?,
            state: State = .stopped,
            history: RestartHistory = RestartHistory()
        ) throws -> RecoveryPlanner.Restoration {
            let observed = Observation(
                owner: owner,
                state: state,
                prior: record,
                exit: nil,
                published: nil,
                hasGuest: false,
                links: nil,
                removing: false
            )
            return try RecoveryPlanner.restoration(
                observed,
                restart: intent,
                afterDaemonRestart: true,
                interrupted: [],
                history: history,
                awaitingDecision: false,
                stop: .none
            )
        }

        let automatic = policy == .always || policy == .unlessStopped
        let coldStart = policy == .always || (policy == .unlessStopped && !manualStop)
        #expect(try plan(nil) == RecoveryPlanner.Restoration(coldStart ? .policy : .keep))

        let attempt = UUID()
        var decisions = Set<RecoveryPlanner.Restoration.Action.Kind>()
        decisions.insert(try plan(nil).action.kind)
        for kind in RestartIntent.Kind.allCases {
            let intent: RestartIntent
            let expected: RecoveryPlanner.Restoration
            switch kind {
            case .requested:
                let request = TransactionID()
                intent = .requested(request)
                expected = .init(.requested(request))
            case .dispatched:
                intent = .dispatched(attempt)
                expected = .init(automatic && !manualStop ? .policy : .keep, resolving: attempt)
                #expect(throws: Problem.self) { try plan(intent, state: .failed) }
            }

            let restored = try JSONDecoder().decode(RestartIntent.self, from: JSONEncoder().encode(intent))
            #expect(restored == intent)
            #expect(restored.kind == kind)
            let decision = try plan(restored)
            #expect(decision == expected)
            decisions.insert(decision.action.kind)
        }
        var history = RestartHistory()
        try history.exited(attempt, code: 1, at: Date())
        let afterExit = try plan(.dispatched(attempt), history: history)
        let eligible = !manualStop && policy.shouldRetry(exit: 1, retries: 0)
        #expect(
            afterExit == RecoveryPlanner.Restoration(eligible ? .retry(attempt) : .keep, resolving: attempt)
        )
        decisions.insert(afterExit.action.kind)
        let expected: Set<RecoveryPlanner.Restoration.Action.Kind> = [
            .requested, coldStart ? .policy : .keep, automatic && !manualStop ? .policy : .keep,
            eligible ? .retry : .keep,
        ]
        #expect(decisions == expected)
    }


    @Test func projectDecisionsRetainOnlyAuthorizedTargets() throws {
        let change = NetworkChange(project: owner.project, requests: [:], subnets: ["10.1.0.0/24"])
        let snapshot = NetworkSnapshot(instance: instance)
        let retiring = ContainerID()
        let stopping = ContainerID()
        func decide(
            _ committed: Bool,
            in observed: NetworkSnapshot?
        ) throws -> RecoveryPlanner.ProjectDecision {
            try RecoveryPlanner.project(
                change,
                committed: committed,
                removing: ["old": retiring],
                foreground: ["new": stopping],
                network: observed
            )
        }

        let decisions: [RecoveryPlanner.ProjectDecision] = [
            .idle, try decide(true, in: nil), try decide(false, in: snapshot), try decide(true, in: snapshot),
        ]
        #expect(decisions.map(\.kind) == [.idle, .waitingForNetwork, .abort, .commit])
        #expect(Set(decisions.map(\.kind)) == Set(RecoveryPlanner.ProjectDecision.Kind.allCases))
        for decision in decisions {
            switch decision.kind {
            case .idle, .waitingForNetwork: #expect(decision.transaction == nil)
            case .abort, .commit: #expect(decision.transaction == change.id)
            }
            let committed = decision.kind == .commit
            #expect(decision.committed == (committed ? change.id : nil))
            #expect(decision.targets("old").remove == (committed ? retiring : nil))
            #expect(decision.targets("new").stop == (committed ? stopping : nil))
        }
    }

    @Test func networkDecisionsFenceReplacedBindings() throws {
        let commit = TransactionID()
        let abort = TransactionID()
        let lease = Lease(instance: instance, owner: owner, links: [], requests: [])
        let binding = NetworkBinding(lease)

        var snapshot = NetworkSnapshot(instance: instance)
        snapshot.transactions = [commit: owner.project, abort: owner.project, TransactionID(): "other"]
        snapshot.provisional[abort] = [lease]
        snapshot.leases[owner] = lease
        snapshot.bindings[owner] = binding

        func resolve(protected: Set<Owner>) throws -> [RecoveryPlanner.Resolution] {
            try RecoveryPlanner.network(
                project: owner.project,
                snapshot: snapshot,
                committed: [commit],
                pendingAbort: abort,
                expectedCommit: commit,
                protected: protected
            )
        }

        let results = try resolve(protected: [])
        #expect(Set(results.map(\.kind)) == Set(RecoveryPlanner.Resolution.Kind.allCases))
        #expect(results.count == 2)
        #expect(results.contains(.commit(commit)))
        #expect(results.contains(.abort(abort, retiring: [binding])))
        #expect(try resolve(protected: [owner]).contains(.abort(abort, retiring: [])))

        func repair() throws -> RecoveryPlanner.AttachmentRepair {
            try RecoveryPlanner.attachment(
                owner: owner,
                observed: binding,
                current: snapshot,
                binding: binding,
                lease: lease,
                verifiedStorage: true
            )
        }

        let attached = try repair()
        #expect(attached == .detach(binding))
        snapshot.bindings[owner] = NetworkBinding(lease)
        #expect(throws: Problem.self) { try repair() }
        snapshot.bindings[owner] = nil
        let absent = try repair()
        #expect(absent == .keep)
        #expect(Set([attached.kind, absent.kind]) == Set(RecoveryPlanner.AttachmentRepair.Kind.allCases))
    }


    @Test func cancellationRequiresBothGenerationAndTransfer() throws {
        var registration = NetworkRegistration(
            owner: owner,
            identity: .container(ProjectID(), ContainerID()),
            requests: [],
            instance: instance
        )
        let attempt = Acquisition(registration)
        var state = NetworkSnapshot(instance: instance)
        state.registrations[owner] = registration
        let first = try attempt.next(in: state, instance: instance)
        #expect(first == .invalidate(registration))

        registration.generation = Generation()
        var lease = Lease(instance: instance, owner: owner, links: [], requests: [])
        lease.registration = registration
        state.registrations[owner] = registration
        state.leases[owner] = lease
        #expect(throws: OwnershipConflict.self) { try attempt.next(in: state, instance: instance) }

        registration.transfer = attempt.cancellation
        lease.registration = registration
        state.registrations[owner] = registration
        state.leases[owner] = lease
        let second = try attempt.next(in: state, instance: instance)
        #expect(second == .release(lease))

        state.leases[owner] = nil
        let last = try attempt.next(in: state, instance: instance)
        #expect(last == .complete)
        #expect(Set([first.kind, second.kind, last.kind]) == Set(Acquisition.Step.Kind.allCases))
    }

    @Test func onlyTrackedCleanupCarriesDurableEvidence() {
        let lease = Lease(instance: instance, owner: owner, links: [], requests: [])
        let pending = NetworkRelease(lease, binding: nil)
        let states: [NetworkCoordinator.Cleanup] = [.clear, .unconfirmed, .tracked(pending)]
        #expect(Set(states.map(\.kind)) == Set(NetworkCoordinator.Cleanup.Kind.allCases))
        #expect(states.map(\.record) == [nil, nil, pending])
    }
}
