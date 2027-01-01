import Domain
import Foundation
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct LifecycleKindTests {
    private let record = Record(
        id: ContainerID(),
        service: "app",
        boot: BootConfig(spec: Spec(image: "app", command: ["run"]), digest: "test", arguments: ["run"]),
        manuallyStopped: false,
        pendingCreation: false
    )

    @Test func actionTableExercisesEveryPlanAndStep() {
        let plans = actionExpectations.values.flatMap { $0.values }
        let steps = plans.flatMap { plan -> [Step] in
            guard case .perform(let operations) = plan else { return [] }
            return operations
        }

        #expect(Set(plans.map(\.kind)) == Set(Plan.Kind.allCases))
        #expect(Set(steps) == Set(Step.allCases))
    }


    @Test func controllerKeepsEachPhaseDistinctUntilRetirement() async throws {
        var visited = Set<ControllerLifecycle.Phase.Kind>()

        func observe(
            _ controller: borrowing ControllerLifecycle,
            _ phase: ControllerLifecycle.Phase.Kind,
            _ state: State,
            _ storage: Storage.Kind,
            guest: UUID? = nil
        ) {
            let kind = controller.phaseKind
            visited.insert(kind)
            #expect(kind == phase)
            #expect(controller.state == state)
            #expect(controller.storage.kind == storage)
            #expect(controller.resident?.id == guest)
        }

        var controller = ControllerLifecycle(.absent)
        observe(controller, .absent, .absent, .absent)
        try controller.beginCreation()
        observe(controller, .creating, .creating, .absent)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: record.service)
        let disk = try await files.prepareDisk(record.boot, using: FakeRuntime())
        try controller.created(disk)
        observe(controller, .created, .created, .blocked)

        let binding = offlineBinding()
        let attempt = binding.id
        let permit = try controller.reserve(attempt)
        observe(controller, .reserved, .starting, .blocked)
        let dispatch = try controller.dispatch(permit, binding: binding)
        observe(controller, .launching, .starting, .blocked)

        let factory = FakeRuntime()
        let machine = ContainerRuntime(
            container: dispatch.generation.container,
            factory: factory,
            clock: ContinuousClock()
        )
        let (session, _) = try await machine.start(dispatch, binding: binding)
        try controller.accept(session)
        controller.updateRecord { $0.pendingCreation = nil }
        observe(controller, .running, .running, .available, guest: attempt)
        let retiring = try controller.beginStop()
        observe(controller, .stopping, .stopping, .available, guest: attempt)

        controller.fail()
        observe(controller, .failed, .failed, .available, guest: attempt)
        let receipt = try await retiring.retire()
        try controller.retire(receipt)
        observe(controller, .stopped, .stopped, .available)

        let replacement = offlineBinding()
        let restart = replacement.id
        let permission = try controller.reserve(restart)
        let retry = try controller.dispatch(permission, binding: replacement)
        let (next, events) = try await machine.start(retry, binding: replacement)
        try controller.accept(next)
        let vm = try #require(await factory.current)
        await vm.exit(1)
        var iterator = events.makeAsyncIterator()
        guard case .exited(let exit) = await iterator.next() else { throw Problem("Expected exit") }
        try controller.retire(exit, exited: true)
        observe(controller, .exited, .exited, .available)
        controller.markDeletion()
        try controller.beginRemoval()
        observe(controller, .removing, .removing, .blocked)
        try controller.removed()
        observe(controller, .absent, .absent, .absent)

        #expect(visited == Set(ControllerLifecycle.Phase.Kind.allCases))
    }

    @Test(arguments: Storage.Kind.allCases)
    func restoringStorageNeverAssumesALiveVM(_ kind: Storage.Kind) {
        let storage: Storage
        let expected: State
        switch kind {
        case .absent: (storage, expected) = (.absent, .absent)
        case .available: (storage, expected) = (.available(record), .stopped)
        case .blocked: (storage, expected) = (.blocked(.retiring(record)), .failed)
        }

        let controller = ControllerLifecycle(storage)
        #expect(controller.storage.kind == kind)
        #expect(controller.storage.record?.id == (kind == .absent ? nil : record.id))
        #expect(controller.removing == (kind == .blocked))
        #expect(controller.state == expected)
        #expect(controller.resident == nil)
    }


    @Test(arguments: StorageLifecycle.Progress.Kind.allCases)
    func retirementDoesNotProvePhysicalRemoval(_ kind: StorageLifecycle.Progress.Kind) throws {
        let progress: StorageLifecycle.Progress
        switch kind {
        case .removed:
            progress = .removed
            try progress.verifyRemoval()
        case .retired:
            progress = .retired(PendingDiskRemoval(id: record.id, reason: "in use"))
            let pending = try #require(throws: PendingDiskRemoval.self) { try progress.verifyRemoval() }
            #expect(pending.id == record.id)
        }
        #expect(progress.kind == kind)
    }


    @Test func stopIntentSeparatesPersistenceFromRestartInterruption() {
        let intents = StopIntent.allCases
        #expect(Set(intents) == [.none, .unsaved, .interrupting, .interrupted])
        #expect(Set(intents.filter(\.needsWrite)) == [.unsaved, .interrupting])
        #expect(Set(intents.filter(\.interruptsRestart)) == [.interrupting, .interrupted])
    }

    @Test func publicationCannotOverrideAPendingDecision() {
        var outcomes = Set<RetryDelivery.Decision>()
        for published in [false, true] {
            let pending = RetryDelivery.decide(awaitingCommit: true, published: published)
            let settled = RetryDelivery.decide(awaitingCommit: false, published: published)
            #expect(pending == .waitForCommit)
            #expect(settled == (published ? .launch : .suppress))
            outcomes.formUnion([pending, settled])
        }
        #expect(outcomes == Set(RetryDelivery.Decision.allCases))
    }

    @Test(arguments: RetrySchedule.Kind.allCases)
    func cancellationClearsEveryRetryReservation(_ kind: RetrySchedule.Kind) {
        let deadline = ContinuousClock.now
        let ticket = RestartTicket(container: record.id, exit: UUID(), deadline: deadline)
        var retry: RetrySchedule
        switch kind {
        case .idle: retry = .idle
        case .waiting: retry = .waiting(ticket)
        case .deferred: retry = .deferred(ticket)
        case .preparing: retry = .preparing(ticket)
        }

        #expect(retry.kind == kind)
        #expect(retry.deadline == (kind == .waiting ? deadline : nil))
        retry.cancel()
        #expect(retry.kind == .idle)
        #expect(retry.deadline == nil)
        #expect(retry.deferred == nil)
        #expect(!retry.due(ticket, at: deadline))
    }

    @Test(arguments: Controller.ReconciliationIntent.Kind.allCases)
    func onlySupersededTargetsLoseTheirRetry(_ kind: Controller.ReconciliationIntent.Kind) {
        let target = ContainerID()
        let intent: Controller.ReconciliationIntent
        switch kind {
        case .resume: intent = .resume
        case .prepareCommand: intent = .prepareCommand(superseding: [target])
        }

        #expect(intent.kind == kind)
        let dispositions = [intent.disposition(for: target), intent.disposition(for: ContainerID())]
        if kind == .prepareCommand {
            let all = Set(dispositions + [Controller.ReconciliationIntent.resume.disposition(for: target)])
            #expect(all == Set(Controller.ReconciliationIntent.RetryDisposition.allCases))
        }
        #expect(intent.disposition(for: target) == (kind == .resume ? .resume : .cancel))
        #expect(intent.disposition(for: nil) == (kind == .resume ? .resume : .cancel))
        #expect(intent.disposition(for: ContainerID()) == (kind == .resume ? .resume : .enqueue))
    }
}


extension LifecycleKindTests {
    @Test func rollbackRequiresTheOriginalDiskAndGuest() throws {
        let attempt = UUID()
        let owner = Owner(project: "demo", service: record.service)
        let lease = Lease(instance: InstanceID(), owner: owner, links: [], requests: [])
        let exit = ExitSnapshot(code: 1, retries: 0, retryAt: .now)
        let prior = Observation(
            owner: owner,
            state: .exited,
            prior: record,
            exit: exit,
            published: nil,
            hasGuest: false,
            links: nil,
            removing: false
        )
        let change = try Change(.up, current: prior, resolved: record.boot)
        var permission = LaunchRollback(transaction: TransactionID(), change: change, allocation: lease)
        permission.disk = .checkpointed(record.id)
        permission.attempt = attempt
        try permission.validate(resident: attempt, stored: record.id, lease: lease.id)

        #expect(throws: Problem.self) {
            try permission.validate(resident: UUID(), stored: record.id, lease: lease.id)
        }
        #expect(throws: Problem.self) {
            try permission.validate(resident: attempt, stored: ContainerID(), lease: lease.id)
        }
        #expect(throws: Problem.self) {
            try permission.validate(resident: attempt, stored: record.id, lease: UUID())
        }

        #expect(permission.previousExit?.code == 1)
        permission.supersedeWithStop()
        #expect(permission.previousExit == nil)
        #expect(permission.allocation == nil)
        #expect(permission.disk.kind == .checkpointed)
    }

    @Test(arguments: LaunchRollback.Disk.Kind.allCases)
    func storageCompensationIsBoundToTheObservedEffect(_ kind: LaunchRollback.Disk.Kind) throws {
        let effect: LaunchRollback.Disk
        switch kind {
        case .unchanged: effect = .unchanged
        case .preparing: effect = .preparing
        case .created: effect = .created(record.id)
        case .checkpointed: effect = .checkpointed(record.id)
        }
        #expect(effect.kind == kind)
        try effect.validate(kind == .preparing ? nil : record.id)
        if kind != .unchanged {
            #expect(throws: Problem.self) { try effect.validate(ContainerID()) }
        }
    }

    @Test func replacementCanOnlySupersedeTheDispatchedAttempt() throws {
        let exit = UUID()
        let first = UUID()
        let replacement = UUID()

        var history = RestartHistory()
        try history.exited(exit, code: 1, at: Date())
        try history.dispatch(first, after: exit)
        try history.replaceDispatch(first, with: replacement)
        #expect(history.attempts == 1)
        #expect(throws: Problem.self) { try history.replaceDispatch(first, with: UUID()) }
        #expect(throws: Problem.self) { try history.exited(first, code: 1, at: Date()) }
        try history.exited(replacement, code: 1, at: Date())
        #expect(history.unconsumed?.generation == replacement)
    }
}
