import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import TestModel
import Testing

@testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct DurableAttempt {
    let work: AutomaticAttempt.Work
    let files: ContainerFiles
    let id: TransactionID
    var handoff: ShutdownHandoff { ShutdownHandoff(home: files.home) }

    init(_ work: AutomaticAttempt.Work, home: URL, id: TransactionID) throws {
        self.work = work
        self.files = try ContainerFiles(home: home, project: "demo", service: "app")
        self.id = id
    }

    func reserve(clock: ManualClock? = nil) throws {
        let clock = try clock ?? ManualClock(wallNow: budget()?.retryAt ?? Date())
        let dispatch = NetworkDispatch(automatic: true, clock: clock)
        switch work {
        case .commit:
            try files.reserveDecision(DecisionAttempt(id: id, subject: .candidate(nil), dispatch: dispatch))
        case .abort: try files.reserveDecision(DecisionAttempt(id: id, subject: .abort, dispatch: dispatch))
        case .release: try files.reserveRelease(#require(try files.pendingRelease()), under: dispatch)
        case .allocation:
            let entry = try registration()
            let target = try container()
            try files.reserveAcquisition(
                AllocationAdmission(
                    pending: NetworkRelease(acquiring: entry),
                    target: target,
                    revision: files.allocationRevision(target, matching: nil),
                    timing: .recovery(clock)
                )
            )
        case .shutdown: try handoff.beginAutomaticRecovery()
        }
    }

    private func registration() throws -> NetworkRegistration {
        let url = files.home.appendingPathComponent("registration.json")
        return try JSONDecoder().decode(NetworkRegistration.self, from: Data(contentsOf: url))
    }

    func exhaustOneSlot(clock: ManualClock? = nil) throws {
        try reserve(clock: clock)
        guard work == .allocation else { return }
        let entry = try registration()
        var refused = NetworkSnapshot(instance: entry.instance)
        refused.conflicts[entry.owner] = TransactionID()
        try resolve(.conflict(refused), for: entry.owner)
    }

    private func resolve(_ evidence: NetworkRelease.Evidence, for owner: Owner) throws {
        let target = try container()
        let pending = try #require(try files.pendingNetworkRelease(target))
        try files.resolveNetworkRelease(pending.resolve(evidence, owner: owner, target: target))
    }

    func finish() throws {
        switch work {
        case .commit: try files.simulateCompletion(id)
        case .abort: try files.finishAbort(AbortCompletion(project: files.project, id: id))
        case .release:
            try files.finishRelease(
                ReleaseCompletion(project: files.project, release: #require(try files.pendingRelease()))
            )
        case .allocation:
            let url = files.home.appendingPathComponent("lease.json")
            let lease = try JSONDecoder().decode(Lease.self, from: Data(contentsOf: url))
            try resolve(.restored(lease), for: lease.owner)
        case .shutdown: try handoff.complete(shutdownProof(#require(try handoff.current()).target))
        }
    }

    private func container() throws -> ContainerID {
        guard let record = try files.load() else { throw Problem("Missing allocation owner") }
        return record.id
    }

    func budget() throws -> RecoveryAttempts? {
        try files.db.read { rows in
            switch work {
            case .commit: return try rows.get(files.operation)?.decisionAttempts
            case .abort: return try rows.get(files.cleanupAttempts(.abort))
            case .release: return try rows.get(files.cleanupAttempts(.subnets))
            case .allocation: return try rows.get(files.index)?.allocationAttempts
            case .shutdown:
                struct Entry: Decodable { let attempts: RecoveryAttempts }
                let key = Key<Data>("daemon", "shutdown")
                return try rows.data(key).map { try JSONDecoder().decode(Entry.self, from: $0).attempts }
            }
        }
    }
}


private func awaitMarker(_ name: String, in home: URL) async throws {
    let deadline = ContinuousClock.now + .seconds(12)
    while !FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path) {
        guard ContinuousClock.now < deadline else { throw Problem("Not reached: \(name)") }
        try await Task.sleep(for: .milliseconds(5))
    }
}


extension RecoveryContractTests {
    @Test func abortObservationCannotSpendARetryOrBypassTheDeadline() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let first = try await setup(runtime, clock: clock)
        let attempt = try await prepareAttempt(.abort, runtime: runtime)
        var conflict = try await runtime.networks.perform(.inspect)
        conflict.receipts[attempt.id] = NetworkReceipt(project: "demo", projectID: nil, decision: .commit)
        await #expect(throws: Problem.self) {
            try await Reconciler.reconcile(
                project: "demo",
                snapshot: conflict,
                storage: attempt.files,
                networks: runtime.networks,
                automatic: true,
                clock: clock
            )
        }
        #expect(try attempt.budget() == nil)

        try attempt.files.reserveDecision(
            DecisionAttempt(
                id: attempt.id,
                subject: .abort,
                dispatch: NetworkDispatch(automatic: false, clock: clock)
            )
        )
        await first.beginShutdown()
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(1))
        #expect(try attempt.budget()?.started == 0)
        #expect(try await runtime.networks.perform(.inspect).transactions[attempt.id] == "demo")
        clock.advance(by: .seconds(1))
        try await next.waitForConfirmations([attempt.id])
        #expect(try attempt.files.pendingAbort() == nil)
        #expect(try await runtime.networks.perform(.inspect).transactions.isEmpty)
        #expect(await next.isolated.isEmpty)
        try await next.shutdown()
    }

    @Test func earlySubnetScanCanAcceptEvidenceButCannotResend() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let attempt = try await prepareAttempt(.release, runtime: runtime)
        let release = try #require(try attempt.files.pendingRelease())
        let target = ReconciliationTarget.retiredNetwork("demo", release)
        try attempt.files.reserveRelease(release, under: NetworkDispatch(automatic: false, clock: clock))

        let deadline = await daemon.review(target)
        #expect(deadline == clock.now + .seconds(1))
        #expect(try attempt.budget()?.started == 0)
        #expect(try attempt.files.pendingRelease() == release)

        try await deliver(attempt, to: runtime.networks)
        #expect(await daemon.review(target) == nil)
        #expect(try attempt.files.pendingRelease() == nil)
        #expect(try attempt.budget() == nil)
        try await daemon.shutdown()
    }

    @Test func commandSurveyCannotReopenAnExhaustedCandidate() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/commitDuringSurvey"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let attempt = try await prepareAttempt(.commit, runtime: runtime)
        for _ in 0..<3 { try attempt.exhaustOneSlot() }
        let before = try #require(try attempt.budget())
        try #require(before.exhausted)
        let next = await daemon.handle(request(.project(.up, ["other": offline], [])))
        try #require(next.code != 0)
        try #require(try await runtime.networks.perform(.inspect).transactions[attempt.id] == "demo")
        try #require(try attempt.budget() == before)
        try #require(await runtime.launchRequests == 0)
        try? await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingDecisionBudgetCannotReopenAnExhaustedCandidate() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/lostCommitWindow"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        _ = try await setup(runtime)
        let attempt = try await prepareAttempt(.commit, runtime: runtime)
        for _ in 0..<3 { try attempt.exhaustOneSlot() }
        try #require(try attempt.budget()?.exhausted == true)
        let key = attempt.files.operation
        try attempt.files.db.update { rows in
            let original = try #require(try rows.data(key))
            var value = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            try #require(value.removeValue(forKey: "decisionAttempts") != nil)
            try rows.write(key, JSONSerialization.data(withJSONObject: value))
        }
        let reopened = try DurableAttempt(.commit, home: home, id: attempt.id)
        try #require(throws: Problem.self) { try reopened.reserve(clock: ManualClock()) }
        try trial.finish(.passed)
    }

    @Test(arguments: [AutomaticAttempt.Work.commit, .abort, .release, .allocation])
    func automaticRetriesHonorStoredDeadlineAfterReopen(_ work: AutomaticAttempt.Work) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        _ = try await setup(runtime)
        let attempt = try await prepareAttempt(work, runtime: runtime)
        let clock = ManualClock()

        if work == .allocation {
            let record = try #require(try attempt.files.load())
            let membership = try #require(try attempt.files.membership())
            var authority = RestorationAuthority()
            let restoration = try authority.begin(
                record.id,
                afterDaemonRestart: true,
                revision: attempt.files.allocationRevision(record.id, matching: nil),
                reason: .policy,
                ports: Set(record.boot.spec.ports.map(\.endpoint)),
                dependencies: LaunchDependencies(record.boot.spec.dependsOn, in: membership)
            )
            try attempt.files.postponeAllocation(restoration, until: clock.wallNow.addingTimeInterval(90))
            #expect(throws: Problem.self) { try attempt.reserve(clock: clock) }
            #expect(try attempt.budget() == nil)
            clock.advance(by: .seconds(90))
        }

        for delay in work == .allocation ? [90, 180] : [3, 10] {
            try attempt.exhaustOneSlot(clock: clock)
            let prior = try #require(try attempt.budget())
            #expect(prior.retryAt == clock.wallNow.addingTimeInterval(Double(delay)))

            let reopened = try DurableAttempt(work, home: home, id: attempt.id)
            clock.advance(by: .seconds(delay - 1))
            #expect(throws: (any Error).self) { try reopened.reserve(clock: clock) }
            #expect(try reopened.budget() == prior)
            clock.advance(by: .seconds(1))
        }
        try attempt.exhaustOneSlot(clock: clock)
        #expect(try attempt.budget()?.exhausted == true)
        if work == .allocation {
            let trial = try Evidence.Trial(["boundary/constructed/continuation/allocationReset"])
            let file = attempt.files
            let original = try #require(try attempt.budget())
            try #require(throws: Problem.self) {
                try file.db.update { rows in
                    var intent = try #require(try rows.get(file.index))
                    intent.resetAllocation()
                    try rows.put(file.index, intent)
                }
            }
            try #require(try attempt.budget() == original)
            try trial.finish(.passed)
        }
    }

    @Test(.serialized, arguments: AutomaticAttempt.required)
    func lastRecoverySlotSurvivesProcessDeath(_ input: AutomaticAttempt) async throws {
        try await RecordedScenario.attempt(input).verify()
    }

    private func prepareAttempt(
        _ work: AutomaticAttempt.Work,
        runtime: FakeRuntime
    ) async throws -> DurableAttempt {
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let change = NetworkChange(project: "demo", requests: [:], subnets: [try #require(lan.subnet)])
        var id = change.id
        switch work {
        case .commit, .abort:
            let request = try files.begin(change, deleting: [:], declaration: nil)
            try await runtime.networks.perform(.prepare(request))
            if work == .commit {
                try files.decide(id, activating: [], leases: [:], declaration: nil)
            } else {
                try files.deferAbort(id)
            }
        case .release:
            try NetworkReservationStore(files).save(NetworkReservations([:], unattached: [lan]))
            try NetworkReservationStore.clear(in: home, project: "demo")
            id = try #require(try files.pendingRelease()).id
            try await runtime.networks.perform(.declare("demo", [try #require(lan.subnet)]))
        case .allocation:
            let saved = try await files.prepare(runtime.resolve(connected), runtime: runtime)
            _ = try files.activatedFixture(saved)
            let state = try await runtime.networks.perform(.define(files.networkDefinition()))
            let registration = try #require(state.registrations[owner])
            try JSONEncoder().encode(registration).write(to: home.appendingPathComponent("registration.json"))
        case .shutdown:
            try ShutdownHandoff(home: home).record(.network)
        }
        return try DurableAttempt(work, home: home, id: id)
    }

    private func deliver(_ attempt: DurableAttempt, to manager: NetworkManager) async throws {
        switch attempt.work {
        case .commit: try await manager.perform(.commit(attempt.id))
        case .abort: try await manager.perform(.abort(attempt.id))
        case .release: try await manager.perform(.declare(owner.project, []))
        case .allocation:
            let project = ProjectSpec(name: owner.project, services: ["app": connected])
            let defined = try await manager.perform(.define(attempt.files.networkDefinition()))
            var requests = RestorationRequest.requests([project], reservations: [:])
            try #require(requests.count == 1)
            let registration = try #require(defined.registrations[owner])
            requests[0].registration = registration
            let result = try await manager.perform(.restore(requests))
            let lease = try #require(result.leases[owner])
            try JSONEncoder().encode(lease).write(to: home.appendingPathComponent("lease.json"))
        case .shutdown:
            let prior = try await manager.perform(.inspect)
            try await manager.perform(.handoff(.init(instance: prior.instance, previous: prior.session)))
        }
    }

    func runAttempt(_ input: AutomaticAttempt, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let initial = try await setup(runtime)
        let attempt = try await prepareAttempt(input.work, runtime: runtime)
        try attempt.exhaustOneSlot()
        try attempt.exhaustOneSlot()
        let remaining = try #require(try attempt.budget())
        let exhausted = try remaining.reservingNext()
        try #require(throws: Problem.self) { try exhausted.reservingNext() }

        let location = home
        let transaction = attempt.id
        let responder = Task {
            guard input.cut.acknowledged else { return }
            try await awaitMarker("request", in: location)
            try await deliver(attempt, to: runtime.networks)
            try Data().write(to: location.appendingPathComponent("ack"))
        }
        defer { responder.cancel() }

        trace.mark("writer")
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [
                location = location as URL, input = input as AutomaticAttempt,
                transaction = transaction as TransactionID
            ] in
            let writer = try DurableAttempt(input.work, home: location, id: transaction)
            if input.cut != .beforeReservation { try writer.reserve() }
            if input.cut.dispatched { try Data().write(to: location.appendingPathComponent("request")) }
            if input.cut.acknowledged { try await awaitMarker("ack", in: location) }
            if input.cut == .saved { try writer.finish() }
            try terminateWriter(at: input.id, witness: location.appendingPathComponent("writer"))
        }
        try await responder.value
        let witness = try String(contentsOf: location.appendingPathComponent("writer"), encoding: .utf8)
        trace.check("reached", expected: true, actual: witness == input.id)
        let expected = input.cut == .beforeReservation ? remaining : exhausted
        let actual = try attempt.budget()
        trace.check(
            "durable budget",
            expected: true,
            actual: actual == (input.cut == .saved ? nil : expected)
        )
        if input.cut == .sent {
            try await awaitMarker("request", in: home)
            try await deliver(attempt, to: runtime.networks)
        }

        let restored = Daemon(home: home, runtime: runtime, catalog: await initial.catalog)
        try await restored.restore(StartupCleanup.run(in: home))
        let reconciliation = Daemon.Reconciliation.networkChanged
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await restored.reconcile(reconciliation)
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("budget cleared", expected: true, actual: try attempt.budget() == nil)
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
            trace.check("launches", expected: 0, actual: await runtime.launchRequests)
            let state = try await runtime.networks.perform(.inspect)
            trace.check("transactions", expected: 0, actual: state.transactions.count)
        }
        try await restored.shutdown()
    }
}
