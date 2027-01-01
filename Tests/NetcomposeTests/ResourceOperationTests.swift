import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

// Step through one journal boundary at a time for the interruption tests.
// These deliveries use the same owner queue as a running candidate.
extension CandidateInventory {
    mutating func apply(_ key: ResourceKey) async throws {
        try await applyReady([key])
    }

    mutating func applyReady(_ keys: [ResourceKey]) async throws {
        let cancellation = CancellationFence()
        defer { cancellation.revoke() }
        try await enqueue(keys, cancellation: cancellation)
        while pending != nil {
            try Task.checkCancellation()
            if await waitingForOwners().isEmpty { try await collect() }
            if pending != nil { await Task.yield() }
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ResourceOperationTests {
    private let fixture = RecoveryContractTests()

    @Test func progressDistinguishesCyclesFromMissingProducers() throws {
        let trial = try Evidence.Trial(["boundary/constructed/convergence/waitGraph"])
        let tx = TransactionID()
        let project = ResourceFact(.project(tx))
        let a = ResourceFact(.network(tx))
        let b = ResourceFact(.network(TransactionID()))
        let key = ResourceKey.network(TransactionID())
        let missing = ResourceFact(key, attempt: UUID())
        let otherAttempt = ResourceFact(key, attempt: UUID())

        var graph = ResourceProgress()
        graph.register(project, via: .requiring([a, missing]))
        graph.register(a, via: .requiring([b]))
        graph.register(b, via: .requiring([a]))
        graph.register(otherAttempt, via: .observed)
        let blocked = graph.diagnose(required: [project])
        try #require(blocked.missing == [missing])
        try #require(blocked.cycles == [[a, b]])
        try #require(blocked.reachable == [otherAttempt])
        try #require(blocked.explanation.contains(missing.description))

        var open = graph
        open.register(a, via: .requiring([missing]))
        let unregistered = open.diagnose(required: [project])
        try #require(unregistered.cycles.isEmpty)
        try #require(unregistered.missing == [missing])

        graph.register(b, via: .external)
        let waiting = graph.diagnose(required: [project])
        try #require(waiting.cycles.isEmpty)
        try #require(waiting.reachable == [a, b, otherAttempt])
        try #require(waiting.missing == [missing])

        graph.register(missing, via: .deadline(.now + .seconds(1)))
        let resolved = graph.diagnose(required: [project])
        try #require(resolved.reachable.contains(project))
        try #require(resolved.explanation.isEmpty)
        try trial.finish(.passed)
    }

    @Test func restorationProgressTracksDependenciesByIdentity() throws {
        let trial = try Evidence.Trial(["boundary/constructed/convergence/restorationWaitGraph"])
        let app = fixture.owner
        let db = Owner(project: app.project, service: "db")
        let appID = ContainerID()
        let dbID = ContainerID()
        let members = [app: appID, db: dbID]
        let membership = ProjectMembership(id: ProjectID(), assigned: ["app": appID, "db": dbID])
        var authority = RestorationAuthority()
        func attempt(_ target: ContainerID, needs: String) -> RestorationAttempt {
            authority.begin(
                target,
                afterDaemonRestart: true,
                revision: 0,
                reason: .policy,
                ports: [],
                dependencies: LaunchDependencies([needs], in: membership)
            )
        }
        let launch = attempt(appID, needs: "db")
        let dependency = attempt(dbID, needs: "app")
        var result = ResourceInventory.Result()
        result.wait(app, attempt: launch, for: [db])
        result.wait(db, attempt: dependency, for: [app])
        var retries = HostRetries()
        let now = ContinuousClock.now
        retries.reconcile(result, submitted: nil, at: now, wallTime: Date())

        let blocked = retries.progress(members: members, running: [], at: now)
        let cycle = try #require(blocked.cycles.first)
        try #require(cycle.count == 2)
        try #require(Set(cycle.map(\.attempt)) == [launch.diagnosticID, dependency.diagnosticID])
        try #require(blocked.missing.isEmpty)
        try #require(retries.progress(members: members, running: [db], at: now).explanation.isEmpty)

        retries.cancel(db)
        let external = retries.progress(members: members, running: [], at: now)
        try #require(external.explanation.isEmpty)
        let replaced = retries.progress(members: [app: appID, db: ContainerID()], running: [db], at: now)
        try #require(replaced.missing.count == 1)
        try #require(replaced.missing.first?.target == dbID)
        try #require(retries.hasWaiters)
        try trial.finish(.passed)
    }

    @Test func replacementUsesCurrentIntentAndGuest() throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/01-decision"])
        let id = TransactionID()
        func next(_ intent: RestartIntent?, guest: Bool = false, stopped: Bool = false) -> Replacement {
            Replacement.evaluate(request: id, demand: intent, hasGuest: guest, stopping: stopped)
        }

        try #require(next(.requested(id), guest: true) == .stopCurrent)
        try #require(next(.requested(id)) == .launch)
        try #require(next(.requested(id), stopped: true) == .superseded)
        try #require(next(.requested(TransactionID())) == .superseded)
        try #require(next(nil, guest: true) == .superseded)
        try #require(next(.dispatched(UUID())) == .awaitingOutcome)
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func staleAcceptanceCannotReplaceAStop(confirmed: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/01-stale/confirmed=\(confirmed)"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": fixture.offline], selected: [])
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try file.load())
        let targets = ["app": record.id]
        let survey = try file.restartSnapshot(targets)
        let pending = NetworkChange(project: "demo", requests: [:])

        if confirmed {
            _ = try await workspace.run(.stop, selected: [])
        } else {
            try file.recordStops([record])
        }
        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        let current = try reopened.restartSnapshot(targets)
        try #require(current != survey)
        try #require(throws: Problem.self) { try reopened.acceptRestart(pending, expecting: survey) }
        try #require(try reopened.pendingOperations().isEmpty)
        try #require(try reopened.restartSnapshot(targets) == current)
        try #require(try reopened.restartIntent(record.id) == nil)
        try #require(try reopened.interruptedStops().isEmpty == confirmed)
        try #require(try reopened.load()?.manuallyStopped == true)
        if !confirmed {
            // Re-capturing the head after the survey is exactly the bug.
            // Run the real writer against the changed input and roll it back.
            enum Rollback: Error { case probe([String: ContainerID]?) }
            let retained = try reopened.verifiedStops()?.targets
            do {
                try reopened.db.update { rows in
                    try reopened.recordRestart(pending.id, expecting: current, in: rows)
                    try #require(try rows.get(reopened.index)?.restart == .requested(pending.id))
                    throw Rollback.probe(try reopened.stopInventory(in: rows)?.verified.targets)
                }
            } catch Rollback.probe(let rebased) {
                try ResourceMutation.rebasedRestart.verify(retained, mutant: rebased) { $0 == targets }
            }
            try #require(try reopened.interruptedStops() == [record.id])
            _ = try await workspace.run(.stop, selected: [])
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func oneChangedMemberRejectsTheEntireOriginalSnapshot() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/01-set"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["a": fixture.offline, "b": fixture.offline], selected: [])
        let a = try ContainerFiles(home: home, project: "demo", service: "a")
        let b = try ContainerFiles(home: home, project: "demo", service: "b")
        let left = try #require(try a.load())
        let right = try #require(try b.load())
        let targets = ["a": left.id, "b": right.id]
        let survey = try a.restartSnapshot(targets)
        try b.recordStops([right])
        let snapshot = try a.restartSnapshot(targets)
        try #require(throws: Problem.self) {
            try a.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: survey)
        }
        try #require(try a.restartSnapshot(targets) == snapshot)
        try #require(try a.restartIntent(left.id) == nil)
        try #require(try a.pendingOperations().isEmpty)
        try #require(try b.interruptedStops() == [right.id])
        _ = try await workspace.run(.stop, selected: [])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func oldRequestCannotAdoptARecreatedName() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/01-successor"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        let old = try #require(try file.load())
        let survey = try file.restartSnapshot(["app": old.id])
        _ = try await project.run(.down, selected: [])
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        let successor = try #require(try file.load())
        try #require(old.id != successor.id)
        let current = try file.restartSnapshot(["app": successor.id])
        try #require(throws: Problem.self) {
            try file.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: survey)
        }
        try #require(try file.restartSnapshot(["app": successor.id]) == current)
        try #require(try file.restartIntent(successor.id) == nil)
        try #require(try file.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingDispatchCannotPublishOverLaterStop() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/resource/01-missingDispatch"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let workspace = await daemon.workspace("demo")
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        _ = try await workspace.run(.up, specs: ["app": fixture.offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let prior = try #require(try file.load())
        let targets = ["app": prior.id]
        let original = try file.restartSnapshot(targets)
        let request = try file.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: original
        )
        try #require(try file.pendingOperation()?.replacement == original)

        // The manual bit is true on both sides of this race.
        try file.recordLaunch(prior.id, request: request.id, attempt: UUID())
        let stop = try file.recordStops([prior])
        try #require(throws: Problem.self) {
            try file.decide(request.id, activating: [prior], leases: [:], declaration: nil)
        }
        try #require(try file.pendingStop(for: prior) == stop.group)
        try #require(try !file.committed(request.id))
        try #require(try file.restartIntent(prior.id) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func acceptedBeforeStopCannotPublishLateGuest() async throws {
        let trial = try Evidence.Trial(["boundary/executed/resource/01-late"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        _ = try await project.run(.up, specs: ["app": fixture.connected], selected: [])
        let saved = try #require(try file.load())
        await runtime.pauseNextReply()
        let restart = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let guest = try #require(await runtime.current)
        let gate = try #require(await runtime.gates.last)
        guard case .dispatched = try file.restartIntent(saved.id) else {
            await runtime.resumeLaunch()
            throw Problem("Replacement not dispatched")
        }
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        do {
            try await LifecycleRegressionTests().waitFor("durable stop") {
                try file.interruptedStops().contains(saved.id)
            }
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        try #require(await restart.value.code != 0)
        try #require(await stop.value.code == 0)
        try #require(!gate.isPublished)
        try #require(await guest.code == 0)
        try #require(try file.restartIntent(saved.id) == nil)
        try #require(try file.load()?.manuallyStopped == true)
        try await daemon.shutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}


extension ResourceOperationTests {
    @Test func candidateCompletionRechecksTheCheckpointDiskAndStopOwner() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/observationOwner"])
        let home = fixture.home
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let app = try Controller(files: files, runtime: runtime)
        let spec = fixture.offline
        try await app.apply(.up, spec: spec)
        try await app.apply(.stop)

        func admit(_ action: Action) async throws -> ProjectResources {
            let selection = try await Controller.withMutations([app]) { slots in
                let item = try await app.memberDemand(
                    action,
                    spec: action == .up ? spec : nil,
                    using: slots.permit(for: app)
                )
                return try await ProjectResources.submit([try #require(item)], networks: runtime.networks)
            }
            guard case .project(let project) = selection else { throw Problem("Missing candidate") }
            return project
        }
        let up = try await admit(.up)
        let tx = up.transaction
        let member = try #require(try up.snapshot().status.members["app"]?.target)
        var inventory = try CandidateInventory(up)
        let container = ResourceKey.container(tx, member)
        for key in [.network(tx), container, .allocation(tx, member), container, container] {
            try await inventory.apply(key)
        }
        let current = try up.snapshot()
        try #require(current.status.members["app"]?.disk == .checkpoint)
        let gate = try #require(up.gates[app.owner])
        let receipt = try await up.targets[0].borrow {
            try await DiskResource.apply(.checkpoint, to: $0, transaction: tx, gate: gate)
        }
        func save() throws {
            try files.record(
                .disk(member, receipt),
                from: CandidateWriter(.disk(tx, member), generation: current.intent.deliveryOwner),
                against: current
            )
        }
        let name = LogCheckpoint.key(member.id)
        let checkpoint = try #require(try files.db.read { try $0.get(name) })
        var other = checkpoint
        other.revision = UUID()
        try files.db.update { try $0.put(name, other) }
        try #require(throws: Problem.self) { try save() }
        try files.db.update { try $0.put(name, checkpoint) }
        let disk = try files.directory.appendingPathComponent("rootfs.ext4")
        let original = home.appendingPathComponent("saved")
        try manager.moveItem(at: disk, to: original)
        try Data("replacement".utf8).write(to: disk)
        try #require(throws: Problem.self) { try save() }
        try #require(try up.snapshot() == current)
        try manager.removeItem(at: disk)
        try manager.moveItem(at: original, to: disk)
        try #require(throws: Problem.self) {
            try files.record(
                .disk(member, receipt),
                from: CandidateWriter(.disk(tx, member), generation: ResourceQueue().generation),
                against: current
            )
        }
        try save()
        _ = try await up.result()

        let removal = try await admit(.down)
        let id = removal.transaction
        var stopping = try CandidateInventory(removal)
        try await stopping.apply(.network(id))
        try await stopping.apply(.container(id, member))
        let fenced = try removal.snapshot()
        try #require(fenced.status.members["app"]?.fenced == true)
        let previous = try #require(await runtime.gates.last)
        #expect(previous.isPublished && !previous.acceptsConnections)
        #expect(app.availability.available(in: nil) == nil)
        #expect(await app.state == .stopping)
        try await #require(throws: Problem.self) { try await app.stoppedTarget(for: id) }
        try await removal.targets[0].borrow { try await app.haltMember(for: id, using: $0.permit) }
        let stale = try await app.stoppedTarget(for: tx)
        try #require(throws: Problem.self) {
            try files.record(
                .container(member, .stopped(stale)),
                from: CandidateWriter(.container(id, member), generation: fenced.intent.deliveryOwner),
                against: fenced
            )
        }
        try #require(try removal.snapshot() == fenced)
        _ = try await removal.result()
        try #require(try files.load() == nil)
        try await app.shutdown()
        try trial.finish(.passed)
    }

    enum LaunchCut: String, CaseIterable { case live, exit, withdrawal, missingIntent }

    @Test(arguments: LaunchCut.allCases)
    func registeredUpRetainsItsDependencyRule(_ cut: LaunchCut) async throws {
        let rule: String
        switch cut {
        case .live, .exit: rule = "boundary/executed/launchClaim/registeredUp/exit=\(cut == .exit)"
        case .withdrawal, .missingIntent: rule = "boundary/constructed/launchClaim/\(cut.rawValue)"
        }
        let trial = try Evidence.Trial([rule])
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["app": worker, "db": fixture.offline]
        try #require(await daemon.handle(fixture.request(.project(.up, specs, []))).code == 0)
        try #require(await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))).code == 0)

        let app = try await daemon.workspace("demo").existing("app")
        let db = try await daemon.workspace("demo").existing("db")
        let original = try #require(await runtime.guests[db.owner])
        let accepted = try await Controller.withMutations([app]) { slots in
            let demand = try await app.memberDemand(.up, spec: worker, using: slots.permit(for: app))
            var item = try #require(demand)
            item.dependencies = ["db": db.availability]
            return try await ProjectResources.submit([item], networks: runtime.networks)
        }
        guard case .project(let resources) = accepted else { throw Problem("Missing up candidate") }
        var inventory = try CandidateInventory(resources)
        let tx = resources.transaction
        let member = try #require(try resources.snapshot().status.members["app"]?.target)
        let dispatch = ResourceKey.container(tx, member)

        // Stop at the last delivery, after disk and attachment receipts are durable.
        let preparation: [ResourceKey] = [
            .network(tx), dispatch, .allocation(tx, member), dispatch, dispatch,
            .disk(tx, member), .allocation(tx, member),
        ]
        for key in preparation { try await inventory.apply(key) }
        let snapshot = try resources.snapshot()
        try #require(snapshot.intent.action == .up && snapshot.enables(dispatch))
        try #require(snapshot.status.members["app"]?.attachment != nil)
        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        func deliveries() throws -> [[String]] {
            try files.db.read {
                try $0.select("SELECT state FROM launch_deliveries WHERE candidate=?", [tx.description])
            }
        }
        try #require(try deliveries().isEmpty)
        try #require(await runtime.launchRequests == 2)

        switch cut {
        case .exit:
            await original.exit(0)
            try await LifecycleRegressionTests().waitFor("db exit before dispatch") {
                await db.state == .exited
            }
            let refusal = try await #require(throws: Problem.self) { try await inventory.apply(dispatch) }
            try #require(refusal.description.contains("awaiting db"))
            try #require(try deliveries().isEmpty)
            try #require(await runtime.launchRequests == 2)
        case .live:
            try await inventory.apply(dispatch)
            try #require(try deliveries() == [["started"]])
            try #require(await runtime.launchRequests == 3)

        case .withdrawal, .missingIntent:
            let lease = try #require(snapshot.status.members["app"]?.attachment)
            let probe = WriterProbe { writer in
                try Self.withdrawReservedLaunch(
                    writer,
                    files: files,
                    member: app,
                    lease: lease,
                    db: db.availability,
                    removeIntent: cut == .missingIntent
                )
            }
            let results = try await inventory.queue.submitCandidates(
                [(dispatch, probe)],
                using: resources.authorizeDelivery(snapshot),
                cancellation: CancellationFence()
            )
            _ = try await results[0].value()
            try #require(try deliveries() == [["unsent"]])
            try #require(await runtime.launchRequests == 2)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private static func withdrawReservedLaunch(
        _ writer: CandidateWriter,
        files: ContainerFiles,
        member: Controller,
        lease: Lease,
        db: DependencySource,
        removeIntent: Bool
    ) throws {
        guard case .container(let tx, _) = writer.key else { throw Problem("Missing VM writer") }
        let saved = try files.launchFixture(.up(tx))
        let input = LaunchInput(
            owner: saved.owner,
            record: saved.record,
            reason: .up(tx),
            transaction: tx,
            membership: saved.membership,
            dependencies: saved.dependencies,
            lease: lease,
            history: saved.history,
            demand: saved.demand,
            stopping: false,
            occupied: false,
            disk: saved.disk,
            deadline: nil
        )
        let binding = NetworkBinding(lease)
        let slot = try member.launches.reserve(
            input,
            sources: ["db": db],
            registration: writer,
            attempt: binding.id,
            clock: ContinuousClock(),
            command: nil,
            store: files
        )
        try files.beginWithdrawal(tx, failure: nil)
        try #require(try files.candidate(tx).decision == .withdrawing)
        if removeIntent {
            try files.db.update { rows in
                let key = try files.operationKey(tx, in: rows)
                var operation = try #require(try rows.get(key))
                operation.intent = nil
                try rows.put(key, operation)
            }
        }

        let failure = try #require(throws: Problem.self) { try slot.delivery.begin(binding) }
        let expected = removeIntent ? "Missing candidate intent" : "Launch prerequisites changed"
        try #require(failure.description.contains(expected))
    }

    @Test func eachDeliveryCanBeRebuiltFromTheJournal() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/eachDeliveryCanBeRebuiltFromTheJournal"
        ])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let app = try Controller(files: files, runtime: runtime)
        let spec = fixture.offline

        let accepted = try await Controller.withMutations([app]) { slots in
            let work = try await app.memberDemand(.up, spec: spec, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(work)], networks: runtime.networks)
        }
        guard case .project(let resources) = accepted else {
            throw Problem("Missing candidate")
        }

        var inventory = try CandidateInventory(resources)
        let id = resources.transaction
        let original = try files.candidate(id)
        let other = try await LaunchFixture(home: home.appendingPathComponent("other"))
        await other.hold()
        try await other.withdraw()
        try await other.app.shutdown()
        let member = try #require(original.status.members["app"]?.target)
        let keys: [ResourceKey] = [
            .network(id), .container(id, member), .allocation(id, member), .container(id, member),
            .container(id, member), .disk(id, member), .allocation(id, member), .container(id, member),
            .project(id),
        ]

        for (index, expected) in keys.enumerated() {
            let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
            let current = try reopened.candidate(id)
            try #require(current.status.revision == UInt64(index))
            try #require(current.keys.filter(current.enables) == [expected])
            try #require(try await Controller.withMutations([app], ifBusy: false) { _ in true })
            let foreign = CandidateMember("app", ContainerID())
            try #require(throws: Problem.self) {
                try reopened.record(
                    .container(foreign, .requireAllocation),
                    from: CandidateWriter(.container(id, member), generation: current.intent.deliveryOwner),
                    against: current
                )
            }
            try #require(throws: Problem.self) {
                try reopened.record(
                    .disk(member, other.disk),
                    from: CandidateWriter(.disk(id, member), generation: current.intent.deliveryOwner),
                    against: current
                )
            }
            if expected == .project(id) {
                try await Controller.withMutations([app]) { slots in
                    let launch = try await app.activationRecord(for: id, using: slots.permit(for: app))
                    let stale = ProjectDecision.Launch(
                        owner: launch.owner,
                        transaction: launch.transaction,
                        allocation: nil,
                        record: launch.record,
                        restored: launch.restored,
                        generation: launch.generation,
                        restartAttempt: launch.restartAttempt
                    )
                    let invalid: [[DecisionEvidence]] = [
                        [], [.launched(launch), .launched(launch)], [.launched(stale)],
                    ]
                    for evidence in invalid {
                        try #require(throws: Problem.self) {
                            try reopened.commitActivation(
                                current,
                                evidence: evidence,
                                command: nil
                            )
                        }
                    }
                }
            }
            try #require(try reopened.candidate(id) == current)
            try await inventory.apply(expected)
            try #require(throws: Problem.self) {
                try reopened.record(
                    .network(nil, [:]),
                    from: CandidateWriter(.network(id), generation: original.intent.deliveryOwner),
                    against: original
                )
            }
        }
        let decided = try files.candidate(id)
        try #require(decided.committed)
        try #require(decided.status.members["app"]?.attempt != nil)
        try await inventory.apply(.container(id, member))
        let result = try await accepted.result()
        try #require(result.map(\.state) == [.running])
        try #require(await runtime.launchRequests == 1)
        try #require(try files.pendingOperations().isEmpty)
        try await app.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func candidateOwnerSurvivesObserverLoss(cancel: Bool) async throws {
        try await observeSettlement(cancel: cancel, traffic: false)
    }

    @Test func settlementDuringMetadataTraffic() async throws {
        try await observeSettlement(cancel: false, traffic: true)
    }

    private func observeSettlement(cancel: Bool, traffic: Bool) async throws {
        let condition = traffic ? "competing" : "cancel=\(cancel)"
        let trial = try Evidence.Trial(["boundary/executed/convergence/candidateObserver/\(condition)"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let app = try Controller(files: files, runtime: runtime)
        let spec = fixture.offline
        let admission = try await Controller.withMutations([app]) { slots in
            let work = try await app.memberDemand(.up, spec: spec, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(work)], networks: runtime.networks)
        }
        guard case .project(let project) = admission else { throw Problem("Missing candidate") }
        defer { project.releaseBindings() }
        let queue = app.launches.resources
        let tx = project.transaction
        let target = try #require(try project.snapshot().status.members["app"]?.target)
        let key = ResourceQueue.Key.candidate(.container(tx, target))
        let cancellation = CancellationFence()
        await runtime.pauseNextLaunch()
        // Discard the receipt and register no subscription.
        _ = try await project.enqueue(cancellation: cancellation)
        try await runtime.waitForLaunch()
        do {
            if cancel {
                cancellation.revoke()
                try await LifecycleRegressionTests().waitFor("child cancellation") {
                    await runtime.pausedLaunchWasCancelled
                }
            }
            for _ in 0..<8 {
                await queue.request(key)
                await queue.rescan()
            }
            try #require(await queue.version(of: key) != nil)
            try #require(await queue.version(of: .project(tx)) != nil)
            try #require(try files.candidate(tx).decision == .open)
            try #require(try files.load()?.id == target.id)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        func settle() async throws {
            await runtime.resumeLaunch()
            try await LifecycleRegressionTests().waitFor("candidate settlement") {
                await queue.version(of: .project(tx)) == nil
            }
        }
        if traffic {
            try await MetadataTraffic.during(in: home) { try await settle() }
        } else {
            try await settle()
        }
        try #require(await queue.version(of: key) == nil)
        try #require(await runtime.launchRequests == 1)
        try #require(await runtime.gates.first?.isPublished == !cancel)
        try #require(await app.hasGuest == !cancel)
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.load()?.id == (cancel ? nil : target.id))
        try await app.shutdown()
        try trial.finish(.passed)
    }

    @Test func suspendedMemberCannotKeepAnotherMembersMutationSlot() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/suspendedMemberCannotKeepAnotherMembersMutationSlot"
        ])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        let specs = [
            "db": fixture.offline, "app": Spec(image: fixture.image, command: ["run"], dependsOn: ["db"]),
        ]
        await runtime.pauseNextLaunch(after: 1)
        let task = Task { try await workspace.run(.up, specs: specs, selected: []) }
        try await runtime.waitForLaunch()
        let database = try await workspace.existing("db")
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let tx = try #require(try files.pendingOperation()?.change.id)
        let snapshot = try files.candidate(tx)
        let app = try #require(snapshot.status.members["app"]?.target)
        let key = ResourceQueue.Key.candidate(.container(tx, app))
        let queue = database.launches.resources
        try #require(await queue.version(of: key) != nil)
        for _ in 0..<10 {
            await queue.request(.project(tx))
            await queue.request(key)
            await queue.rescan()
        }
        try #require(try files.candidate(tx) == snapshot)
        let available = try await Controller.withMutations([database], ifBusy: false) { _ in true }
        let visible = await database.state
        await runtime.resumeLaunch()
        _ = try await task.value
        try #require(await queue.version(of: key) == nil)
        try #require(await runtime.launchRequests == 2)
        try #require(available)
        try #require(visible == .starting)
        try #require(await database.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func stopResultFollowsTheReleaseOfItsOwnAllocation(damage: Bool) async throws {
        let trial = try Evidence.Trial([
            damage
                ? "boundary/executed/convergence/missingStoppedOwner"
                : "boundary/executed/convergence/stopResultFollowsTheReleaseOfItsOwnAllocation"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let vm = try #require(await runtime.current)
        await vm.loseDetach()

        let pending = await daemon.handle(request(.project(.stop, nil, ["app"])))
        let id = try #require(pending.operationID)
        try #require(pending.code == 2, "\(pending.stderr)")
        let storage = LocalStorage(home: home)
        try #require(try storage.result(id)?.outcomes == ["app": .pending])

        if damage {
            let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
            let target = try #require(try file.load()?.id)
            let key = Key<Data>("stopped-allocations", target.description)
            let saved = try #require(try file.db.read { try $0.data(key) })
            try file.db.update { try $0.write(key, nil) }
            try #require(try storage.operationInventory().issues[id.uuidString] != nil)
            let report = await daemon.handle(request(.health))
            try #require(report.stdout.contains(id.uuidString))
            try #require(!report.stdout.contains("pending operations 0,"))
            try file.db.update { try $0.write(key, saved) }
        }
        clock.advance(by: .milliseconds(999))
        _ = await daemon.reconcile(.project("demo"))
        try #require(try storage.result(id)?.outcomes == ["app": .pending])
        clock.advance(by: .milliseconds(1))
        let repair = await daemon.reconcile(.project("demo"))
        try #require(repair.code == 0, "\(repair.stderr)")
        try #require(try storage.result(id)?.outcomes == ["app": .achieved])
        try #require(await daemon.observeResult(id).code == 0)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension ResourceOperationTests {
    @Test func withdrawalDeliversAllocationAndDiskKeysAfterVMAbsence() async throws {
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let app = try Controller(files: files, runtime: runtime)
        let spec = fixture.connected
        let accepted = try await Controller.withMutations([app]) { slots in
            let work = try await app.memberDemand(.up, spec: spec, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(work)], networks: runtime.networks)
        }
        guard case .project(let project) = accepted else { throw Problem("Missing candidate") }
        defer { project.releaseBindings() }
        var inventory = try CandidateInventory(project)
        let id = project.transaction
        for _ in 0..<16 {
            let key = try #require(try await inventory.nextProposal())
            if key == .project(id) { break }
            try await inventory.apply(key)
        }
        try #require(await app.hasGuest)
        let trial = try Evidence.Trial(["boundary/executed/withdrawal/owner"])
        let foreign = try CandidateAssignment(queue: app.launches.resources, work: [])
        try #require(throws: UnknownDecision.self) {
            try foreign.withdraw(id, in: project.storage, failure: nil)
        }
        try #require(try files.candidate(id).decision == .open)
        try project.beginWithdrawal()
        let current = try files.candidate(id)
        try #require(current.request.needsNetwork)
        try #require(!(project.storage is any ProjectIntake))
        try #require(!(project.storage is any NetworkStore))
        try #require(!(app.projectIntake is any ProjectJournal))
        try #require(throws: UnknownDecision.self) {
            _ = try files.settleWithdrawal(WithdrawalSettlement(untracked: id))
        }
        try #require(try files.candidate(id) == current)
        try #require(try await runtime.networks.perform(.inspect).transactions[id] == "demo")
        let target = try #require(current.status.members["app"]?.target)
        let item = try #require(project.targets.first)
        var cleanup = WithdrawalMember(item: item, decision: current)
        // Early child notifications cannot act on a live guest.
        try await cleanup.apply(.allocation(id, target))
        try await cleanup.apply(.disk(id, target))
        try #require(await app.hasGuest)
        try #require(try files.load()?.id == target.id)
        var observed = [ResourceKey]()
        for _ in 0..<16 {
            guard let key = await cleanup.nextProposal() else { break }
            if key != .container(id, target) {
                try #require(await !app.hasGuest)
                observed.append(key)
            }
            try await cleanup.apply(key)
        }
        try #require(observed == [.allocation(id, target), .disk(id, target)])
        try #require(try await cleanup.resolve().failure == nil)
        let group = project.withdrawal(current, on: app.launches.resources)
        try #require(group.nextProposal() == .register)
        try #require(try await group.converge().isEmpty)
        try #require(try await runtime.networks.perform(.inspect).transactions[id] == nil)
        try #require(try files.pendingAbort() == nil)
        try trial.finish(.passed)
        try #require(try files.load() == nil)
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 1)
        try await app.shutdown()
    }

    @Test func withdrawalInvalidatesQueuedDispatchBeforeCleanup() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/withdrawalFence"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let app = try Controller(files: files, runtime: runtime)
        let spec = fixture.offline
        let admission = try await Controller.withMutations([app]) { slots in
            let item = try await app.memberDemand(.up, spec: spec, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(item)], networks: runtime.networks)
        }
        guard case .project(let project) = admission else { throw Problem("Missing candidate") }
        let id = project.transaction
        var inventory = try CandidateInventory(project)
        for _ in 0..<7 {
            let key = try #require(try await inventory.nextProposal())
            try await inventory.apply(key)
        }
        let snapshot = try files.candidate(id)
        let owner = try #require(snapshot.status.members["app"]?.target)
        let queued = try #require(try await inventory.nextProposal())
        try #require(queued == .container(id, owner))
        try #require(await app.activationStatus(id) == .prepared(owner.id))
        try files.beginWithdrawal(id)

        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        try reopened.beginWithdrawal(id)
        try #require(try reopened.candidate(id).decision == .withdrawing)
        try #require(throws: Problem.self) {
            try reopened.record(
                .container(owner, .resident(UUID())),
                from: CandidateWriter(queued, generation: snapshot.intent.deliveryOwner),
                against: snapshot
            )
        }
        try await inventory.apply(queued)
        await #expect(throws: CancellationError.self) { try await admission.result() }
        try #require(await runtime.launchRequests == 0)
        try #require(try reopened.pendingOperations().isEmpty)
        try await app.shutdown()
        try trial.finish(.passed)
    }
}


extension ResourceOperationTests {
    @Test(arguments: [false, true])
    func diskReadinessPrecedesVMReservation(expired: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/diskReadiness/\(expired)"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let saved = try await files.prepare(runtime.resolve(fixture.offline), runtime: runtime)
        let record = try files.activatedFixture(saved)
        let folder = try files.directory(for: record)
        let disk = try FileHandle(forUpdating: folder.appendingPathComponent("rootfs.ext4"))
        defer { try? disk.close() }
        var writer = flock()
        writer.l_type = Int16(F_WRLCK)
        writer.l_whence = Int16(SEEK_SET)
        let locked = fcntl(disk.fileDescriptor, F_OFD_SETLK, &writer)
        try #require(locked == 0)
        try #require(try files.availableDirectory(for: record) == nil)

        let clock = ManualClock()
        let deadline = clock.now + .seconds(1)
        let request = Task {
            try await DiskResource.readyDirectory(for: record, in: files, clock: clock, deadline: deadline)
        }
        defer { request.cancel() }
        try await clock.waitForAlarm(in: .milliseconds(50))
        if expired {
            clock.advance(by: .seconds(1))
            await #expect(throws: Problem.self) { try await request.value }
        } else {
            try disk.close()
            clock.advance(by: .milliseconds(50))
            try #require(try await request.value == folder)
        }
        try #require(await runtime.launchRequests == 0)
        try trial.finish(.passed)
    }
}

extension RecoveryContractTests {
    @Test func vacantSelectionsHaveDurableReceipts() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/emptyReceipt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let store = LocalStorage(home: home)
        let valid: [Request.Command] = [
            .project(.start, nil, []), .project(.restart, nil, []),
            .project(.stop, nil, []), .project(.down, nil, []), .down([], .all),
            .project(.stop, nil, ["missing"]), .project(.down, nil, ["missing"]),
        ]
        var accepted = Set<UUID>()
        for command in valid {
            let receipts = AsyncStream<UUID>.makeStream()
            let output = await daemon.handle(request(command), registrations: receipts.continuation)
            receipts.continuation.finish()
            var iterator = receipts.stream.makeAsyncIterator()
            try #require(output.code == 0, "\(output.stderr)")
            let id = try #require(output.operationID)
            try #require(await iterator.next() == id)
            try #require(await iterator.next() == nil)
            try #require(accepted.insert(id).inserted)
            let result = try #require(try store.result(id))
            let expected = request(command).targets
            try #require(Set(result.outcomes.keys) == expected)
            try #require(result.outcomes.values.allSatisfy { $0 == .achieved })
        }
        let invalid: [Request.Command] = [
            .project(.up, [:], []), .project(.up, ["app": offline], ["missing"]),
            .project(.start, nil, ["missing"]), .project(.restart, nil, ["missing"]),
        ]
        for command in invalid {
            let receipts = AsyncStream<UUID>.makeStream()
            let output = await daemon.handle(request(command), registrations: receipts.continuation)
            receipts.continuation.finish()
            var iterator = receipts.stream.makeAsyncIterator()
            try #require(output.code != 0)
            try #require(output.operationID == nil)
            try #require(await iterator.next() == nil)
        }
        try #require(await runtime.launchRequests == 0)
        try #require(try store.membership(project: "demo") == nil)
        try #require(try store.unfinishedRequests().isEmpty)
        try await daemon.shutdown()
        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        for id in accepted {
            let output = await next.observeResult(id)
            try #require(output.code == 0 && output.operationID == id)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func emptySelectionRejectsStaleMembershipAndFailedWrites() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/emptyRollback"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let store = LocalStorage(home: home)
        let command = request(.project(.start, nil, []))
        let stale = OperationRequest(
            id: UUID(),
            input: command,
            action: .start,
            membership: nil,
            targets: [],
            expires: Date().addingTimeInterval(60)
        )
        let db = Database(home: home)
        try #require(await daemon.observeResult(stale.id).code != 0)
        try #require(await daemon.handle(request(.status)).operationID == nil)
        try db.update { rows in
            try #require(try rows.select("SELECT id FROM requests").isEmpty)
            try rows.execute(
                """
                CREATE TRIGGER reject_empty BEFORE INSERT ON requests
                BEGIN SELECT RAISE(ABORT, 'empty admission rejected'); END;
                """
            )
        }
        let receipts = AsyncStream<UUID>.makeStream()
        let output = await daemon.handle(command, registrations: receipts.continuation)
        receipts.continuation.finish()
        var iterator = receipts.stream.makeAsyncIterator()
        try #require(output.code != 0 && output.stderr.contains("empty admission rejected"))
        try #require(output.operationID == nil)
        try #require(await iterator.next() == nil)
        try db.update { rows in
            try rows.execute("DROP TRIGGER reject_empty")
            try #require(try rows.select("SELECT id FROM requests").isEmpty)
        }
        _ = try await daemon.workspace("demo").run(.up, specs: ["app": offline], selected: [])
        try #require(throws: Problem.self) { try store.admitVacantSelection(stale) }
        try #require(try store.pendingRequest(stale.id) == nil)
        try #require(try store.result(stale.id) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func admissionDoesNotExposeHalfASelection() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/atomicSelection"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        let app = try ContainerFiles(home: home, project: "demo", service: "app")
        let db = try ContainerFiles(home: home, project: "demo", service: "db")
        // Keep both candidates open while the dependency's reply is suspended.
        let dependent = Spec(image: image, command: ["serve"], dependsOn: ["db"])
        _ = try await workspace.run(.up, specs: ["app": dependent, "db": offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let originals = try app.db.read { rows in
            try [app, db].map { try rows.get($0.index)?.head }
        }

        // Fail between the two participants. No observer may see a
        // registration, a new head or a reservation for only one service.
        try app.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_second BEFORE INSERT ON operation_participants
                WHEN EXISTS (SELECT 1 FROM operation_participants WHERE project_id=NEW.project_id)
                BEGIN SELECT RAISE(ABORT, 'interrupted admission'); END;
                """
            )
        }
        let command = request(.project(.start, nil, []))
        let receipts = AsyncStream<UUID>.makeStream()
        let rejected = await daemon.handle(command, registrations: receipts.continuation)
        receipts.continuation.finish()
        var iterator = receipts.stream.makeAsyncIterator()
        try #require(
            rejected.code != 0 && rejected.stderr.contains("interrupted admission"),
            "\(rejected.stderr)"
        )
        try #require(await iterator.next() == nil)
        try app.db.update { rows in
            try rows.execute("DROP TRIGGER reject_second")
            let heads = try [app, db].map { try rows.get($0.index)?.head }
            try #require(heads == originals)
            try #require(try rows.select("SELECT id FROM operations").isEmpty)
            try #require(try rows.select("SELECT id FROM requests WHERE terminal=0").isEmpty)
        }
        try #require(await runtime.launchRequests == 2)

        await runtime.pauseNextLaunch()
        let launch = Task { await daemon.handle(command) }
        do {
            try await runtime.waitForLaunch()
            let operations = try app.pendingOperations()
            try #require(operations.count == 2)
            let id = try #require(operations.first?.intent?.operation)
            try #require(operations.allSatisfy { $0.intent?.operation == id })
            try #require(Set(operations.map(\.change.id)).count == 2)
            try app.db.read { rows in
                let names = try rows.select(
                    """
                    SELECT m.service FROM request_members m
                    JOIN operation_participants p ON m.candidate=p.operation_id
                        AND p.service=m.service AND p.container_id=m.disk
                    WHERE m.request=? ORDER BY m.service
                    """,
                    [id.uuidString]
                )
                try #require(names == [["app"], ["db"]])
                for files in [app, db] {
                    let current = try rows.get(files.index)
                    let change = try #require(operations.first { $0.localTargets?[files.service] != nil })
                    try #require(current?.head?.operation == change.change.id)
                }
            }
        } catch {
            await runtime.resumeLaunch()
            _ = await launch.value
            throw error
        }
        await runtime.resumeLaunch()
        let output = await launch.value
        try #require(output.code == 0, "\(output.stderr)")
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}

extension ResourceOperationTests {
    @Test func independentOwnersCanReportInEitherOrder() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/independentOwners"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let spec = fixture.offline
        let members = try ["a", "b"].map { name in
            try Controller(
                files: ContainerFiles(home: home, project: "demo", service: name),
                runtime: runtime
            )
        }
        let accepted = try await Controller.withMutations(members) { slots in
            var work = [Work]()
            for member in members {
                let item = try await member.memberDemand(.up, spec: spec, using: slots.permit(for: member))
                work.append(try #require(item))
            }
            return try await ProjectResources.submit(work, networks: runtime.networks)
        }
        guard case .project(let graph) = accepted else { throw Problem("Missing project") }
        let tx = graph.transaction
        var inventory = try CandidateInventory(graph)
        try await inventory.apply(.network(tx))
        let first = try graph.snapshot()
        let a = try #require(first.status.members["a"]?.target)
        let b = try #require(first.status.members["b"]?.target)
        try #require(first.enables(.container(tx, a)))
        try #require(first.enables(.container(tx, b)))
        try #require(!first.enables(.project(tx)))

        // Both containers can act. Neither can write the other's result.
        let request = ResourceObservation.container(b, .requireAllocation)
        for source in [ResourceKey.container(tx, a), .container(TransactionID(), b)] {
            try #require(throws: Problem.self) {
                try graph.storage.record(
                    request,
                    from: CandidateWriter(source, generation: first.intent.deliveryOwner),
                    against: first
                )
            }
        }
        let target = try #require(graph.targets.first { $0.change.owner.service == a.name })
        let registration = try MemberRegistration(target, in: graph, current: first)
        try await #require(throws: Problem.self) {
            try await registration.allocation.reconcile(
                first,
                using: CandidateWriter(.allocation(tx, a), generation: first.intent.deliveryOwner)
            )
        }
        try #require(try graph.snapshot() == first)

        // Deliver b before a even though a was registered first.
        try await inventory.apply(.container(tx, b))
        let declaration = try graph.snapshot()
        let missing = ResourceKey.allocation(tx, b)
        let owners = Set(declaration.keys)
        let incomplete = declaration.progress(registered: owners.subtracting([missing]))
        try #require(
            incomplete.missing == [ResourceFact(missing, attempt: declaration.status.members["b"]?.attempt)]
        )
        try #require(incomplete.cycles.isEmpty)
        try #require(!incomplete.reachable.contains(ResourceFact(.project(tx))))
        let restored = declaration.progress(registered: owners, deadlines: [missing: .now + .seconds(1)])
        try #require(restored.reachable.contains(ResourceFact(.project(tx))))
        try #require(restored.explanation.isEmpty)

        try #require(declaration.enables(.allocation(tx, b)))
        try #require(declaration.enables(.container(tx, a)))
        try #require(!declaration.enables(.allocation(tx, a)))
        try #require(!declaration.enables(.container(tx, b)))
        try #require(throws: Problem.self) {
            try graph.storage.record(
                .container(a, .requireAllocation),
                from: CandidateWriter(.allocation(tx, b), generation: declaration.intent.deliveryOwner),
                against: declaration
            )
        }
        try await inventory.apply(.allocation(tx, a))
        try #require(try graph.snapshot() == declaration)

        // Drop the in-memory notification order and finish from the store.
        let completed = try await accepted.result()
        try #require(completed.map(\.state) == [.running, .running])
        try #require(await runtime.launchRequests == 2)
        for member in members { try await member.shutdown() }
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func writerWaitDoesNotBlockIndependentService() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/independentDiskWait"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        let specs = ["a": offline, "b": offline]
        _ = try await project.run(.up, specs: specs, selected: [])
        let initial = await runtime.launchOwners.map(\.service)
        try #require(initial.sorted() == ["a", "b"])
        let gates = await runtime.gates
        try #require(gates.count == 2 && gates.allSatisfy(\.isPublished))
        try #require(gates[0].batch === gates[1].batch)
        _ = try await project.run(.stop, selected: [])

        let files = try ContainerFiles(home: home, project: "demo", service: "a")
        let disk = try FileHandle(forUpdating: files.directory.appendingPathComponent("rootfs.ext4"))
        defer { try? disk.close() }
        var writer = flock()
        writer.l_type = Int16(F_WRLCK)
        writer.l_whence = Int16(SEEK_SET)
        let locked = fcntl(disk.fileDescriptor, F_OFD_SETLK, &writer)
        try #require(locked == 0)

        let start = Task { try await project.run(.start, selected: []) }
        defer { start.cancel() }
        try await clock.waitForAlarm(in: .milliseconds(50))
        try await requireIndependentPublication(runtime)
        try #require(await runtime.launchOwners.map(\.service) == initial + ["b"])
        let waiting = try await project.existing("a")
        try #require(try await Controller.withMutations([waiting], ifBusy: false) { _ in true })
        try disk.close()
        clock.advance(by: .milliseconds(50))
        let result = try await start.value
        try #require(result.allSatisfy { $0.state == .running })
        try #require(await runtime.launchOwners.map(\.service) == initial + ["b", "a"])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private func requireIndependentPublication(_ runtime: FakeRuntime) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await runtime.gates.dropFirst(2).contains(where: \.isPublished) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Problem("Independent publication blocked")
    }

    @Test(arguments: [Action.start, .restart])
    func servicePublishesWhilePeerLaunchIsSuspended(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/independentReply/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "b": offline], selected: [])
        if action == .start { _ = try await project.run(.stop, selected: []) }
        await runtime.pauseNextLaunch()
        let request = request(.project(action, nil, []))
        let command = Task { await daemon.handle(request) }
        do {
            try await runtime.waitForLaunch()
            try await requireIndependentPublication(runtime)
            let gates = await runtime.gates
            try #require(gates.count == 4)
            try #require(!gates[2].isPublished && gates[3].isPublished)
            let anchor = try ContainerFiles(home: home, project: "demo", service: "a")
            let owners = await runtime.launchOwners
            let until = ContinuousClock.now + .seconds(5)
            while try anchor.pendingOperations().count == 2, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(5))
            }
            let outstanding = try anchor.pendingOperations()
            try #require(outstanding.count == 1)
            try #require(outstanding[0].localTargets?.keys.sorted() == [owners[2].service])
        } catch {
            await runtime.resumeLaunch()
            _ = await command.value
            throw error
        }
        await runtime.resumeLaunch()
        let response = await command.value
        try #require(response.code == 0, "\(response.stderr)")
        try #require(await runtime.gates.allSatisfy(\.isPublished))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func servicePublishesDespitePeerDiskTimeout() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/independentDiskTimeout"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "b": offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        let files = try ContainerFiles(home: home, project: "demo", service: "a")
        let disk = try FileHandle(forUpdating: files.directory.appendingPathComponent("rootfs.ext4"))
        defer { try? disk.close() }
        var writer = flock()
        writer.l_type = Int16(F_WRLCK)
        writer.l_whence = Int16(SEEK_SET)
        let locked = fcntl(disk.fileDescriptor, F_OFD_SETLK, &writer)
        try #require(locked == 0)
        let command = Task { await daemon.handle(request(.project(.start, nil, []))) }
        defer { command.cancel() }
        try await clock.waitForAlarm(in: .milliseconds(50))
        try await requireIndependentPublication(runtime)
        clock.advance(by: .seconds(31))
        let result = await command.value
        try #require(result.code == 1, "\(result.stderr)")
        try #require(try await project.existing("b").state == .running)
        try #require(await runtime.gates.last?.isPublished == true)
        try disk.close()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func unsavedStopRetriesLiveVM() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/unsavedStopRetriesLiveVM"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock())
        let project = await daemon.workspace("demo")
        let app = Spec(image: image, command: ["serve"], dependsOn: ["db"])
        _ = try await project.run(.up, specs: ["app": app, "db": offline], selected: [])
        let guests = await runtime.guests
        let dependent = try #require(guests[owner])
        let database = try #require(guests[Owner(project: "demo", service: "db")])
        let member = try await project.existing("app")
        let db = try await project.existing("db")
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let attempt = try #require(await member.residentAttempt)
        let dbID = try #require(await db.containerID)
        let appKey = ReconciliationTarget.container(owner, record.id)
        let dbKey = ReconciliationTarget.container(db.owner, dbID)
        let fault = try WriteInterruption(restartHistoryIn: home, service: "app")
        await dependent.rejectStop(true)
        let reply = await daemon.handle(request(.project(.stop, nil, [])))
        try #require(reply.code != 0 && fault.observed(reply.stderr))
        try #require(await member.obligations.contains(.saveStop))
        try #require(await db.obligations.contains(.saveStop))
        try #require(try files.interruptedStops().isEmpty)
        let keys = await daemon.discoverWork(.memory)
        try #require(keys.contains(appKey) && keys.contains(dbKey))
        _ = await daemon.review(appKey)
        try fault.remove()
        _ = await daemon.review(.container(owner, ContainerID()))
        _ = await daemon.review(dbKey)
        try #require(await database.code == nil)
        try #require(try files.interruptedStops().isEmpty)

        // Storage recovers first. A failed retirement must keep this group.
        _ = await daemon.review(appKey)
        let saved = try #require(try files.pendingStopGroup(for: record))
        try #require(await dependent.code == nil)
        try #require(throws: Problem.self) { try files.recoverLiveStop(record, attempt: attempt) }
        try #require(try files.pendingStopGroup(for: record)?.group == saved.group)
        _ = await daemon.review(dbKey)
        try #require(await database.code == nil)
        await dependent.rejectStop(false)
        _ = await daemon.review(appKey)
        try #require(await dependent.code == 0)
        _ = await daemon.review(dbKey)
        try #require(await database.code == 0)
        try #require(try files.interruptedStops().isEmpty)
        try #require(try files.load()?.manuallyStopped == true)
        _ = try await project.run(.start, selected: ["db", "app"])
        try #require(throws: Problem.self) { try files.recoverLiveStop(record, attempt: attempt) }
        _ = await daemon.review(appKey)
        try #require(await member.state == .running)
        try #require(try files.load()?.manuallyStopped == false)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func stopRetryPreservesOrderAndGroup() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/stopRetryOrder"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        let app = Spec(image: image, command: ["serve"], dependsOn: ["db"])
        _ = try await project.run(.up, specs: ["app": app, "db": offline, "worker": offline], selected: [])
        let guests = await runtime.guests
        let dependent = try #require(guests[owner])
        let database = try #require(guests[Owner(project: "demo", service: "db")])
        let worker = try #require(guests[Owner(project: "demo", service: "worker")])
        let gate = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await dependent.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in gate.stream {}
            throw Problem("Transient stop failure")
        }
        let stop = Task { await daemon.handle(request(.project(.stop, nil, []))) }
        for await _ in entered.stream {}
        try await clock.waitForAlarm(in: .seconds(30))
        clock.advance(by: .seconds(31))
        let response = await stop.value
        try #require(response.code == 2)
        let requestID = try #require(response.operationID)
        gate.continuation.finish()
        try await LifecycleRegressionTests().waitFor("stop released admission") { await daemon.homeAvailable }

        let store = LocalStorage(home: home)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let saved = try #require(try files.pendingStopGroup(for: record))
        let db = try await project.existing("db")
        let dbID = try #require(await db.containerID)
        try #require(saved.members == [record.id, dbID])
        try #require(await worker.code == 0)
        try #require(await database.code == nil)
        let appKey = ReconciliationTarget.container(owner, record.id)
        let dbKey = ReconciliationTarget.container(db.owner, dbID)
        let keys = await daemon.discoverWork(.memory)
        try #require(keys.contains(appKey) && keys.contains(dbKey))
        _ = await daemon.review(dbKey)
        try #require(await database.code == nil)
        try #require(try files.pendingStop(for: record) == saved.group)
        await dependent.observeStop {}
        _ = await daemon.review(appKey)
        try #require(await dependent.code == 0)
        try #require(try store.result(requestID)?.outcomes["db"] == .pending)
        _ = await daemon.review(dbKey)
        try #require(await database.code == 0)
        try #require(try files.interruptedStops().isEmpty)
        try #require(try store.result(requestID)?.code == 0)
        _ = try await project.run(.start, selected: ["db"])
        _ = await daemon.review(dbKey)
        try #require(await db.state == .running)
        try #require(try store.result(requestID)?.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [Action.stop, .down])
    func stopDoesNotBlockUnrelatedVMsOrOvertakeDependents(_ action: Action) async throws {
        let trial = try Evidence.Trial([
            action == .stop
                ? "boundary/executed/convergence/independentStop"
                : "boundary/executed/convergence/independentRemoval"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace("demo")
        let app = Spec(image: image, command: ["serve"], dependsOn: ["db"])
        _ = try await project.run(.up, specs: ["a": offline, "db": offline, "z": app], selected: [])
        let guests = await runtime.guests
        let worker = try #require(guests[Owner(project: "demo", service: "a")])
        let dependent = try #require(guests[Owner(project: "demo", service: "z")])
        let database = try #require(guests[Owner(project: "demo", service: "db")])
        await dependent.pauseBeforeStop {
            try await LifecycleRegressionTests().waitFor("independent VM stopped") { await worker.code == 0 }
            try #require(await database.code == nil)
        }

        let response = await daemon.handle(request(.project(action, nil, [])))
        try #require(response.code == 0, "\(response.stderr)")
        let id = try #require(response.operationID)
        let receipt = try #require(try LocalStorage(home: home).result(id))
        try #require(receipt.outcomes == ["a": .achieved, "db": .achieved, "z": .achieved])
        try #require(await database.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func serviceReceiptsOutrankTheCLIResponse() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/receiptProjection"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["a": offline, "b": offline], selected: [])
        let files = try ContainerFiles(home: home, project: "demo", service: "a")
        let peer = try ContainerFiles(home: home, project: "demo", service: "b")
        let store = LocalStorage(home: home)
        let id = UUID()
        let stop = OperationRequest(
            id: id,
            input: request(.project(.stop, nil, [])),
            action: .stop,
            membership: try files.membership(),
            targets: ["a", "b"],
            expires: Date().addingTimeInterval(30)
        )
        let a = try #require(try files.load())
        let b = try #require(try peer.load())
        let group = try files.recordStops([a, b], including: nil, request: stop)

        func settle(_ name: String) async throws {
            let member = try await workspace.existing(name)
            try await Controller.withMutations([member]) { slots in
                try await member.completeStop(.success(group), using: slots.permit(for: member))
            }
        }
        try await settle("a")
        let presentation = OperationResponse(code: 0, stdout: "done", stderr: "", identities: nil)
        for outcome in ["failed", "superseded"] {
            let trial = try Evidence.Trial(["boundary/constructed/unverifiedOutcome/\(outcome)"])
            try files.db.update { rows in
                let changed = try rows.change(
                    "UPDATE request_members SET outcome=? WHERE request=? AND service='b'",
                    [outcome, id.uuidString]
                )
                try #require(changed == 1)
            }
            try #require(throws: Problem.self) { try store.capture(id, response: nil) }
            try #require(try store.result(id) == nil)
            try #require(try store.operationInventory().issues[id.uuidString] != nil)
            try #require(try await workspace.existing("b").state == .running)
            try trial.finish(.passed)
        }
        // A well-formed outcome can still be false. Neither a live CLI nor
        // a cold scan may turn it into a receipt for the running sibling.
        try files.db.update { rows in
            let changed = try rows.change(
                "UPDATE request_members SET outcome='achieved' WHERE request=? AND service='b'",
                [id.uuidString]
            )
            try #require(changed == 1)
        }
        try #require(throws: Problem.self) { try store.capture(id, response: presentation) }
        try #require(throws: Problem.self) { try store.capture(id, response: nil) }
        try #require(try store.result(id) == nil)
        try #require(try store.operationInventory().issues[id.uuidString] != nil)
        try #require(try await workspace.existing("b").state == .running)
        try files.db.update { rows in
            _ = try rows.change(
                "UPDATE request_members SET outcome=NULL WHERE request=? AND service='b'",
                [id.uuidString]
            )
        }
        let partial = try #require(try store.capture(id, response: presentation))
        try #require(partial.code == 2)
        try #require(partial.outcomes == ["a": .achieved, "b": .pending])
        try await settle("b")
        let final = try #require(try store.result(id))
        try #require(final.code == 0)
        try #require(final.outcomes == ["a": .achieved, "b": .achieved])
        try files.db.update { rows in
            _ = try rows.change(
                "UPDATE request_members SET outcome='failed' WHERE request=? AND service='b'",
                [id.uuidString]
            )
        }
        try #require(throws: Problem.self) { try store.result(id) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension ResourceOperationTests {
    @Test func foregroundWaitsAcrossRejectedReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/foregroundSettlement"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let member = try Controller(files: files, runtime: runtime)
        try await member.apply(.up, spec: fixture.offline)
        let reader = LogSource(controller: member)
        await runtime.rejectLaunch(true)
        let admitted = try await Controller.withMutations([member]) { slots in
            let demand = try await member.memberDemand(.restart, spec: nil, using: slots.permit(for: member))
            return try await ProjectResources.submit([try #require(demand)], networks: runtime.networks)
        }
        guard case .project(let project) = admitted else { throw Problem("Missing replacement") }
        var inventory = try CandidateInventory(project)
        for _ in 0..<12 {
            if try project.snapshot().status.members["app"]?.needsSettlement == true { break }
            let key = try #require(try await inventory.nextProposal())
            try await inventory.apply(key)
        }
        try #require(try project.snapshot().status.members["app"]?.needsSettlement == true)
        try #require(try await !LogSource.canFinishFollowing([reader]))
        await #expect(throws: Problem.self) { try await admitted.result() }
        try #require(await member.state == .stopped)
        try #require(try await LogSource.canFinishFollowing([reader]))
        try await member.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true], [false, true])
    func stopAndExitObserveTheSameReturn(replaced: Bool, local: Bool) async throws {
        let kind = local ? "localStopExitReturn" : "stopExitReturn"
        let trial = try Evidence.Trial(["boundary/executed/convergence/\(kind)/replaced=\(replaced)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": local ? offline : connected], selected: [])
        let member = try await project.existing("app")
        let key = member.owner
        let admission = try await Controller.withMutations([member]) { slots in
            let observed = try await member.observe(for: .stop)
            let item = try Work(
                controller: member,
                change: Change(.stop, current: observed),
                permit: slots.permit(for: member)
            )
            return try StopReconciliation.admit([item])
        }
        let queue = member.launches.resources
        let stop = try #require(admission.participants(on: queue).first)
        let observation = try await queue.submit(stop, as: stop.key)
        _ = try await observation.value()
        var stops = StopReturn(member: stop, evidence: observation)
        let claim = try await Controller.withMutations([member]) { slots in
            try await member.stoppedAllocation(using: slots.permit(for: member))
        }
        try await claim.deliver(to: member)
        if replaced {
            _ = try await project.run(.start, selected: ["app"])
        }
        let before = try await runtime.networks.perform(.inspect)
        if replaced {
            try await #require(throws: (any Error).self) { try await stops.apply(key) }
            try #require(throws: (any Error).self) { try stops.resolve() }
            try #require(await member.hasGuest)
            try #require((before.leases[key] != nil) == !local)
        } else {
            try await stops.apply(key)
            try #require(try stops.resolve().service == key.service)
            try #require(before.leases.isEmpty)
        }
        let after = try await runtime.networks.perform(.inspect)
        try #require(after.leases == before.leases)
        try #require(after.bindings == before.bindings)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension ResourceOperationTests {
    private struct WithdrawBeforeOutput: DiskUnpacker {
        let files: ContainerFiles
        let transaction: TransactionID

        func unpack(_ config: BootConfig, to output: DiskDestination) async throws -> FileHandle {
            try files.beginWithdrawal(transaction, failure: nil)
            return try await output.create { _ in
                Issue.record("A withdrawn candidate started writing the disk")
            }
        }
    }

    private func creationCandidate(
        _ files: ContainerFiles,
        runtime: FakeRuntime,
        spec: Spec
    ) async throws -> ProjectResources {
        let app = try Controller(files: files, runtime: runtime)
        let accepted = try await Controller.withMutations([app]) { slots in
            let work = try await app.memberDemand(.up, spec: spec, using: slots.permit(for: app))
            return try await ProjectResources.submit([try #require(work)], networks: runtime.networks)
        }
        guard case .project(let project) = accepted else { throw Problem("Missing candidate") }
        return project
    }

    @Test func withdrawalStillAcceptsTheCreatedFileForCleanup() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/withdrawal/diskOpen"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let spec = fixture.connected
        let project = try await creationCandidate(files, runtime: runtime, spec: spec)
        defer { project.releaseBindings() }

        let writer = WithdrawBeforeOutput(files: files, transaction: project.transaction)
        let boot = await runtime.resolve(spec)
        try await #require(throws: Problem.self) {
            try await files.materialize(boot, transaction: project.transaction, using: writer)
        }
        try #require(try project.snapshot().decision == .withdrawing)
        try #require(try files.db.read { try $0.keys(StagedDisk.namespace).isEmpty })
        try #require(try FileManager.default.contentsOfDirectory(atPath: files.root.path).isEmpty)
        try #require(try ContainerFiles.unindexedStorage(in: home).isEmpty)
        try trial.finish(.passed)
    }

    @Test func imageReferenceSurvivesDiskRegistrationAndRename() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/catalog/registeredDisk"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let spec = fixture.connected
        let project = try await creationCandidate(files, runtime: runtime, spec: spec)
        defer { project.releaseBindings() }

        let storage = LocalStorage(home: home)
        let boot = await runtime.resolve(spec)
        var disk = try DiskPreparation(files, boot: boot, transaction: project.transaction)
        while disk.phase != .registered { _ = try await disk.advance(using: runtime) }
        try #require(try storage.savedImages() == [spec.image])
        try #require(try storage.durableOwners().issues.isEmpty)
        try #require(throws: Problem.self) { try files.load() }

        let unknown = files.root.appendingPathComponent(".creating-\(disk.id)/unknown")
        try Data().write(to: unknown)
        try #require(try storage.durableOwners().issues["demo"] != nil)
        try FileManager.default.removeItem(at: unknown)
        _ = try await disk.advance(using: runtime)
        try #require(disk.phase == .prepared)
        try #require(try storage.savedImages() == [spec.image])
        try trial.finish(.passed)
    }

    @Test func withdrawalBetweenUnpackAndRegistration() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/withdrawMaterialization"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let spec = fixture.connected
        let files = try ["first", "second", "third"].map {
            try ContainerFiles(home: home, project: "demo", service: $0)
        }
        let members = try files.map { try Controller(files: $0, runtime: runtime) }
        let accepted = try await Controller.withMutations(members) { slots in
            var work = [Work]()
            for member in members {
                let item = try await member.memberDemand(.up, spec: spec, using: slots.permit(for: member))
                work.append(try #require(item))
            }
            return try await ProjectResources.submit(work, networks: runtime.networks)
        }
        guard case .project(let project) = accepted else { throw Problem("Missing project") }
        defer { project.releaseBindings() }
        var inventory = try CandidateInventory(project)
        let tx = project.transaction
        let admission = try project.snapshot()
        try #require(!admission.enables(.network(tx)))
        try #require(admission.request.requests.isEmpty)
        var expected = [Owner: [Domain.Attachment]]()
        for name in ["first", "second", "third"] {
            let member = try #require(admission.status.members[name]?.target)
            try #require(try !project.snapshot().enables(.network(tx)))
            try await inventory.apply(.container(tx, member))
            expected[Owner(project: "demo", service: name)] = spec.networks
            try #require(try project.snapshot().request.requests == expected)
        }
        let initial = try project.snapshot()
        let keys = try #require(try await inventory.readyKeys())
        try #require(keys.count == 4 && keys.allSatisfy(initial.enables))
        try await inventory.applyReady(keys)
        for name in ["first", "second"] {
            let member = try #require(initial.status.members[name]?.target)
            try await inventory.apply(.allocation(tx, member))
            try await inventory.apply(.container(tx, member))
            if name == "first" {
                try await inventory.apply(.container(tx, member))
                try await inventory.apply(.disk(tx, member))
            }
        }
        let staged = files[1]
        let boot = try #require(initial.intent.members["second"]?.boot)
        var late = try DiskPreparation(staged, boot: boot, transaction: tx)
        try #require(late.phase == .configured)
        try #require(try files[0].load()?.pendingCreation == true)
        try staged.beginWithdrawal(tx)
        do {
            _ = try await late.advance(using: runtime)
            Issue.record("A withdrawn reservation was registered")
        } catch is Problem {}
        try #require(try staged.load() == nil)
        let decision = try project.snapshot()
        let group = project.withdrawal(decision, on: members[0].launches.resources)
        let target = try #require(decision.status.members["third"]?.target)
        let third = try #require(project.targets.first { $0.change.owner.service == "third" })
        var cleanup = WithdrawalMember(item: third, decision: decision)
        try #require(await cleanup.nextProposal() == .disk(tx, target))
        try await cleanup.apply(.container(tx, target))
        try #require(await cleanup.nextProposal() == .disk(tx, target))
        let queue = members[0].launches.resources
        let receipt = try await Controller.withMutations([members[0]]) { _ in
            try #require(
                try staged.db.read { try $0.keys(StagedDisk.namespace).contains(target.id.description) }
            )
            let result = try await queue.submit(group, as: .decision(tx))
            let limit = ContinuousClock.now + .seconds(5)
            while try staged.db.read({ try $0.keys(StagedDisk.namespace).contains(target.id.description) }) {
                try #require(ContinuousClock.now < limit)
                await Task.yield()
            }
            try #require(await result.observation() == nil)
            try #require(try files[0].load()?.pendingCreation == true)
            try #require(try !files[0].pendingOperations().isEmpty)
            return result
        }
        try #require(try await receipt.value().isEmpty)
        try #require(try staged.db.read { try $0.keys(StagedDisk.namespace).isEmpty })
        try #require(try FileManager.default.contentsOfDirectory(atPath: staged.root.path).isEmpty)
        try #require(try await runtime.networks.perform(.inspect).leases.isEmpty)
        try #require(await runtime.launchRequests == 0)
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [Action.stop, .down])
    func failedStopAndFailedWriteResumeOriginalOrder(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/stopReplay/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        let files = try app
        let record = try #require(try files.load())
        let original = try #require(try files.db.read { try $0.get(files.index)?.commandRevision })
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER fail_stop BEFORE INSERT ON records
                WHEN NEW.namespace='stops' BEGIN SELECT RAISE(ABORT,'stop fault'); END
                """
            )
        }
        await guest.rejectStop(true)
        let response = await daemon.handle(fixture.request(.project(action, nil, [])))
        try #require(response.code != 0 && response.stderr.contains("stop fault"))
        try #require(await member.obligations.contains(.saveStop))
        try #require(await guest.code == nil)

        try files.db.update { try $0.execute("DROP TRIGGER fail_stop") }
        await guest.rejectStop(false)
        let key = ReconciliationTarget.container(fixture.owner, record.id)
        _ = await daemon.review(key)
        _ = await daemon.review(key)
        try #require(await guest.code == 0)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try files.db.read { try $0.get(files.index)?.commandRevision } == original + 1)
        try #require(await !member.obligations.contains(.saveStop))
        try await send(.project(.start, nil, ["app"]), to: daemon)
        _ = await daemon.review(key)
        try #require(await member.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func restartReopensUnobservedReplacementFromStorage() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/unobservedReplacement"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let files = try app
        let disk = try #require(try files.load()?.id)
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER fail_replaced BEFORE UPDATE OF observed_revision ON operation_participants
                BEGIN SELECT RAISE(ABORT,'replacement fault'); END
                """
            )
        }
        let result = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        let original = try #require(result.operationID)
        try #require(result.stderr.contains("replacement fault"))
        try #require(try files.restartIntent(disk)?.kind == .requested)
        try #require(await runtime.launchRequests == 1)
        try files.db.update { try $0.execute("DROP TRIGGER fail_replaced") }

        for _ in 0..<2 {
            clock.advance(by: .seconds(300))
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
            _ = await daemon.review(.home)
            try await waitFor("original replacement") {
                try LocalStorage(home: home).result(original)?.code == 0
            }
        }
        try #require(try files.restartIntent(disk) == nil)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func interruptedWithdrawalAfterDiskTransfer(connected useNetwork: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/withdrawal/transferred/\(useNetwork)"])
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        try file.db.update {
            try $0.execute(
                """
                CREATE TRIGGER interrupt_withdrawal BEFORE DELETE ON operations
                WHEN OLD.withdrawing=1 BEGIN SELECT RAISE(ABORT,'after-transfer'); END
                """
            )
        }
        await runtime.rejectLaunch(true)
        let result = await daemon.handle(
            request(.project(.up, ["app": useNetwork ? connected : offline], []))
        )
        try #require(result.code != 0 && result.stderr.contains("after-transfer"))
        let tx = try #require(try file.pendingOperations().first?.change.id)
        let participants = try file.db.read {
            try $0.select(
                "SELECT count(*) FROM operation_participants WHERE operation_id=?",
                [tx.description]
            )
        }
        try #require(participants == [["0"]])
        try file.db.update { try $0.execute("DROP TRIGGER interrupt_withdrawal") }

        for _ in 0..<4 {
            clock.advance(by: .seconds(31))
            _ = await daemon.review(.transaction("demo", tx))
            if let id = try file.projectIdentity() { _ = await daemon.review(.project("demo", id)) }
        }
        try #require(try file.pendingOperations().isEmpty)
        try #require(try file.pendingAbort() == nil)
        try #require(try await runtime.networks.perform(.inspect).transactions[tx] == nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
