import Domain
import Foundation
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test func homeCompletionRequiresEveryTargetAndTheSameRecord() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/handoff -> require complete evidence and exact record"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        for name in ["demo", "other"] {
            let files = try ContainerFiles(home: home, project: name, service: "app")
            let controller = try Controller(files: files, runtime: runtime)
            try await controller.apply(.up, spec: offline)
            try await controller.shutdown()
        }

        let journal = ShutdownHandoff(home: home)
        try journal.record(.guests)
        let entry = try #require(try journal.beginAutomaticRecovery())
        let all: Set<String> = ["demo", "other"]
        try #require(entry.projects == all)

        func verify(
            targets: Set<String> = ["demo", "other"],
            remaining: Set<String> = [],
            session: Bool = true,
            builder: Bool = true
        ) throws {
            _ = try HomeRecovery.verify(
                entry.target,
                recovered: verifiedProjects(targets),
                current: ["demo"],
                remaining: remaining,
                sessionConfirmed: session,
                builderConfirmed: builder
            )
        }
        try #require(throws: Problem.self) { try verify(targets: ["demo"]) }
        try #require(throws: Problem.self) { try verify(remaining: ["other"]) }
        try #require(throws: Problem.self) { try verify(session: false) }
        try #require(throws: Problem.self) { try verify(builder: false) }
        try verify()
        try journal.record(.guests)
        try #require(throws: Problem.self) { try journal.complete(shutdownProof(entry.target)) }
        let current = try #require(try journal.current())
        try #require(current != entry)
        try #require(throws: Problem.self) { try journal.includingRetirements(since: entry.target) }
        try journal.complete(shutdownProof(current.target))
        try #require(try ShutdownHandoff(home: home).current() == nil)
        try #require(try journal.beginAutomaticRecovery() == nil)
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true], [false, true])
    func removalSelectsOnlyMatchingRetry(expiryFirst: Bool, remove: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/retry/expiryFirst=\(expiryFirst)/remove=\(remove) -> one disposition"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let app = try Controller(files: files, runtime: runtime, clock: clock)
        try await app.apply(.up, spec: Spec(image: image, command: ["run"], restart: .onFailure(1)))
        let id = try #require(try files.load()?.id)
        let change = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: ["app": id],
            participants: ["app"]
        )
        try files.decide(change.id, activating: [], leases: [:], declaration: nil)
        let receipt = try Reconciler.localCommit(change, storage: files)
        await app.awaitRemoval(change.id, matching: id)
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        if expiryFirst {
            clock.advance(by: .milliseconds(100))
            let limit = ContinuousClock.now + .seconds(5)
            while await app.hasRestartDeadline {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
            try await Controller.withMutations([app]) { _ in }
        }

        let selection = Controller.ReconciliationIntent.prepareCommand(superseding: [
            remove ? id : ContainerID()
        ])
        for _ in 1...2 {
            try await app.confirmDecision(
                transaction: change.id,
                confirmation: receipt,
                removing: nil,
                foreground: nil,
                intent: selection
            )
        }
        try files.finish(receipt.completion)
        clock.advance(by: .seconds(1))
        if !remove {
            let limit = ContinuousClock.now + .seconds(5)
            while await app.state != .running {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
        }
        try await app.shutdown()
        try #require(await runtime.launchRequests == (remove ? 1 : 2))
        try #require(try files.restartHistory(id).attempts == (remove ? 0 : 1))
        try trial.finish(.passed)
    }

    @Test func authorityExpiresOnStop() throws {
        let trial = try Evidence.Trial(["boundary/constructed/authorityExpiresOnStop -> enforce ownership"])
        var authority = RestorationAuthority()
        let target = ContainerID()
        let old = authority.begin(target, afterDaemonRestart: true)
        try #require(authority.permits(old, for: target))
        authority.cancel()
        try #require(!authority.permits(old, for: target))

        let current = authority.begin(target, afterDaemonRestart: true)
        let results = [
            authority.consume(old, for: target),
            authority.consume(current, for: ContainerID()),
            authority.consume(current, for: target),
            authority.consume(current, for: target),
        ]
        try #require(results == [false, false, true, false])
        try trial.finish(.passed)
    }


    @Test func transferProofRejectsUnrelatedBinding() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/transferProofRejectsUnrelatedBinding -> enforce ownership"
        ])
        let original = NetworkRegistration(
            owner: owner,
            identity: .container(ProjectID(), ContainerID()),
            requests: connected.networks,
            instance: InstanceID()
        )
        var prior = Lease(instance: original.instance, owner: owner, links: [], requests: original.requests)
        prior.registration = original
        let old = NetworkBinding(prior)
        let transfer = LeaseTransfer(original)
        let pending = NetworkRelease(prior, binding: old, transfer: transfer)

        var active = prior
        active.registration?.generation = Generation()
        active.registration?.transfer = transfer.operation
        try #require(pending.provesRetirement(of: old, on: active))
        try #require(!pending.provesRetirement(of: NetworkBinding(prior), on: active))
        active.registration?.transfer = UUID()
        try #require(!pending.provesRetirement(of: old, on: active))
        try #require(!transfer.accepts(active.registration))
        try trial.finish(.passed)
    }


    @Test func staleJournalCannotOverwriteReplacement() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/staleJournalCannotOverwriteReplacement -> enforce ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let db = Database(home: home)
        let key = Key<String>("work", "owner")
        let related = Key<String>("work", "receipt")
        try db.update { rows in
            try rows.replace(key, matching: nil, with: "pending")
            try rows.replace(key, matching: "pending", with: "verified")
        }
        try #require(throws: Problem.self) {
            try db.update { rows in
                try rows.replace(related, matching: nil, with: "complete")
                try rows.replace(key, matching: "pending", with: nil)
            }
        }
        try #require(throws: Problem.self) {
            try db.update { try $0.replace(key, matching: nil, with: "another") }
        }
        try db.read { rows in
            try #require(try rows.get(key) == "verified")
            try #require(try rows.get(related) == nil)
        }
        try trial.finish(.passed)
    }


    @Test func shutdownCompletionExpiresOnTheNextAttempt() throws {
        let trial = try Evidence.Trial(["boundary/constructed/shutdown -> expire prior attempt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let journal = ShutdownHandoff(home: home)
        try journal.record(.network)
        let original = try #require(try journal.beginAutomaticRecovery()).target
        let proof = try shutdownProof(original)
        let next = try #require(try journal.beginAutomaticRecovery()).target
        try #require(original.revision == next.revision)
        try #require(original.attempt != next.attempt)

        do {
            try journal.complete(proof)
            Issue.record("Previous recovery attempt cleared the pending shutdown")
        } catch is Problem {}
        try #require(try journal.current()?.target == next)
        try #require(throws: Problem.self) { try journal.includingRetirements(since: original) }
        try journal.complete(shutdownProof(next))
        try #require(try journal.current() == nil)
        try trial.finish(.passed)
    }


    @Test func journalRequiresMatchingProjectAndDecision() throws {
        let trial = try Evidence.Trial(["boundary/constructed/operation -> match project and decision"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let request = try files.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil
        )
        let abort = OperationCompletion(project: "demo", id: request.id, committed: false)
        let wrong = OperationCompletion(project: "other", id: request.id, committed: false)
        try #require(throws: Problem.self) { try files.finish(wrong) }
        try #require(try files.pendingOperation()?.change.id == request.id)

        try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        try #require(throws: Problem.self) { try files.finish(abort) }
        try #require(try files.pendingOperation()?.committed == true)
        let receipt = try Reconciler.localCommit(request, storage: files)
        try files.finish(receipt.completion)
        try #require(try files.pendingOperation() == nil)
        try trial.finish(.passed)
    }


    @Test func handoffNeedsRetirementProof() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/handoffNeedsRetirementProof -> enforce ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let db = Database(home: home)
        let key = Key<ProjectMetadata>("projects", "demo")
        let original = ProjectMetadata()
        let marker = ShutdownHandoff(home: home)
        try db.update { rows in
            try rows.insertProject(original, named: "demo")
            try rows.put(key, original)
        }
        try marker.record(.network)
        let prior = try #require(try marker.current())

        try db.update { try $0.put(key, nil) }
        try #require(throws: Problem.self) { try marker.complete(shutdownProof(prior.target)) }
        try db.update { try $0.put(key, ProjectMetadata()) }
        try #require(throws: Problem.self) { try marker.complete(shutdownProof(prior.target)) }
        try #require(try marker.targets() == ["demo"])

        try db.update { rows in
            try rows.put(key, original)
            try rows.retireProject(key)
        }
        try #require(try marker.targets().isEmpty)
        try #require(throws: Problem.self) { try marker.complete(shutdownProof(prior.target)) }
        let refreshed = try marker.includingRetirements(since: prior.target)
        try marker.complete(shutdownProof(refreshed))
        try #require(try marker.pending() == nil)
        try trial.finish(.passed)
    }


    @Test func restorationRejectsDuplicateDelivery() async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/restorationRejectsDuplicateDelivery -> enforce ownership"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let runtime = FakeRuntime()
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        _ = try files.activatedFixture(pending)
        let controller = try Controller(files: files, runtime: runtime)
        let attempt = try #require(
            try await controller.planRestoration(
                afterDaemonRestart: true,
                interrupted: [],
                resuming: nil
            )
        )
        let allocation = Lease(instance: InstanceID(), owner: owner, links: [], requests: [])
        let accepted = try await controller.receiveRestoration(
            .success(allocation),
            for: attempt,
            registration: nil
        )
        try #require(accepted)
        try await controller.reconcileRestoration(attempt, interrupted: [])
        try await controller.apply(.stop)
        let repeated = try await controller.receiveRestoration(
            .success(allocation),
            for: attempt,
            registration: nil
        )
        try #require(!repeated)
        try await controller.reconcileRestoration(attempt, interrupted: [])
        try #require(await runtime.launchRequests == 1)
        try #require(await controller.state == .stopped)
        try await controller.shutdown()
        try trial.finish(.passed)
    }
}


private func verifiedProjects(_ targets: Set<String>) throws -> VerifiedRecovery {
    let snapshot = NetworkSnapshot(instance: InstanceID())
    let plan = try RecoveryPlan(selected: "", local: targets, network: snapshot)
    return try plan.applied(failures: []).verify(in: snapshot, expected: [], additionalFailures: [])
}

func shutdownProof(_ target: ShutdownTarget) throws -> ShutdownCompletion {
    try HomeRecovery.verify(
        target,
        recovered: verifiedProjects(target.outstanding),
        current: target.outstanding,
        remaining: [],
        sessionConfirmed: true,
        builderConfirmed: true
    )
}


extension ContainerFiles {
    /// Storage fixtures inject the completed external step, including crash cuts.
    func simulateCompletion(_ id: TransactionID) throws {
        try finish(OperationCompletion(project: project, id: id, committed: committed(id)))
    }
}
