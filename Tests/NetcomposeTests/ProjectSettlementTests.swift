import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(DaemonHost) @_spi(Persistence) @_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

actor SettlementNetwork: NetworkService {
    private let network = FakeRuntime().networks
    private var rejectObservation = false
    private var rejectRelease = false
    private(set) var releases = 0

    func loseObservation() { rejectObservation = true }
    func loseRelease() { rejectRelease = true }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if rejectObservation, case .inspect = command {
            rejectObservation = false
            throw Problem("Lost inspection")
        }
        if case .declare(_, let ranges, _) = command, ranges.isEmpty {
            releases += 1
            if rejectRelease {
                rejectRelease = false
                throw Problem("Declaration still held")
            }
        }
        return try await network.perform(command)
    }
}

private actor RemovalCatalog: ImageService {
    private(set) var removals = 0
    nonisolated let gate = AsyncStream<Void>.makeStream()
    private var paused = false
    func hold() { paused = true }

    func recover() async throws {}
    func list() async throws -> [String] { [] }
    func load(_ url: URL, bootstrap: Bool) async throws -> [String] { [] }
    func adoptLegacyTags(_ uses: [ImageUse]) async throws {}
    func prepare(_ project: ProjectSpec, intent: ImageIntent, selected: [String]) async throws -> [String] {
        throw Problem("Unexpected image preparation")
    }

    func remove(_ permission: consuming ImageRemovalPermit) async throws -> [String] {
        guard permission.targets.count == 1 else { throw Problem("Unexpected removal targets") }
        removals += 1
        if paused && removals == 1 { for await _ in gate.stream {} }
        return ["removed"]
    }
}

extension RecoveryContractTests {
    @Test func vacantDownRetiresOnlyAfterAdmission() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/vacantDownAdmission"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = SettlementNetwork()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(FakeRuntime(networkService: network), clock: clock)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: ["app"])
        _ = try await project.run(.down, selected: ["app"])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let original = try #require(try files.projectIdentity())
        let reservations = try files.reservations(validating: nil)
        let before = await network.releases
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_empty_down BEFORE INSERT ON requests
                BEGIN SELECT RAISE(ABORT,'rejected empty down'); END
                """
            )
        }
        let down = request(.project(.down, nil, []))
        let rejected = await daemon.handle(down)
        try #require(rejected.operationID == nil && rejected.stderr.contains("rejected empty down"))
        try #require(try files.projectIdentity() == original)
        try #require(try files.reservations(validating: nil) == reservations)
        try #require(try files.pendingRelease() == nil)
        try #require(await network.releases == before)
        try files.db.update { try $0.execute("DROP TRIGGER reject_empty_down") }

        // No service rows remain to carry this request's release receipt.
        await network.loseRelease()
        let response = await daemon.handle(down)
        try #require(response.code == 2, "\(response.stderr)")
        let id = try #require(response.operationID)
        let store = LocalStorage(home: home)
        let release = try #require(try files.pendingRelease())
        try #require(release.owner == original)
        try #require(try files.projectIdentity() == nil)
        try #require(try store.pendingRequest(id)?.targets.isEmpty == true)
        try #require(try store.result(id)?.code == 2)
        clock.advance(by: .seconds(2))
        _ = await daemon.review(.retiredNetwork(owner.project, release))
        try #require(try files.pendingRelease() == nil)
        try #require(try store.pendingRequest(id) == nil)
        try #require(try store.result(id)?.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func rejectedSurveyPreservesExitDeadline() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/rejectedSurveyRetry"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = SettlementNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let job = Spec(image: image, command: ["run"], restart: .onFailure(1))
        _ = try await project.run(.up, specs: ["app": job, "b": connected], selected: [])
        _ = try await project.run(.stop, selected: ["b"])
        let member = try await project.existing(owner.service)
        let target = try #require(await member.containerID)
        let guest = try #require(await runtime.guests[owner])
        await guest.exit(7)
        try await LifecycleRegressionTests().waitFor("exit retry") { await member.nextDeadline != nil }
        let due = try #require(await member.nextDeadline)
        await network.loseObservation()
        let response = await daemon.handle(request(.project(.start, nil, ["app", "b", "unknown"])))
        try #require(response.operationID == nil && response.stderr.contains("Unknown service"))
        try #require(await member.nextDeadline == due)
        let key = ReconciliationTarget.container(owner, target)
        _ = await daemon.review(key)
        try #require(await runtime.launchRequests == 2)
        clock.advance(by: clock.now.duration(to: due))
        _ = await daemon.review(key)
        _ = await daemon.review(key)
        try #require(await member.state == .running)
        try #require(await runtime.launchRequests == 3)
        try #require(await runtime.launchOwners.last == owner)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func imageRemovalIsIndependentOfResultReaders() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/ownedImageRemoval"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let store = LocalStorage(home: home)
        let input = request(.down([], .all))
        let operation = OperationScope(
            id: OperationID(),
            command: CommandPreparation(input, action: .down),
            ticket: try ProjectTicket(input, in: store),
            now: .now
        )
        let spec = try OperationRequest(
            input: input,
            operation: operation,
            action: .down,
            observed: [],
            now: .now
        )
        let permit = try operation.admit(in: store, resources: [], clock: ContinuousClock()).binding(spec)
        let change = try await project.registerChange(.down, selected: [], permit: permit)
        let catalog = RemovalCatalog()
        let launches = await daemon.launches
        let prepared = PreparedHome(storage: store, projects: [:], inherit: store.startupDecisions)
        let delivery = ImageDelivery(home: prepared, catalog: catalog, launches: launches)
        let removal = permit.imageCompletion(using: delivery)
        let registration = ProjectRegistration(owner: .change(project, change), imageRemoval: removal)
        let notices = AsyncStream<UUID>.makeStream()
        let observation = try await registration.enqueue(
            on: launches.resources,
            ticket: RequestTicket(input: input, operation: operation),
            exclusions: daemon,
            signal: ResourceNotice(spec.id, events: notices.continuation)
        )
        // No daemon project watcher or operation subscriber is installed.
        try await LifecycleRegressionTests().waitFor("independent image removal") {
            await catalog.removals == 1
        }
        guard case .resource(let result) = observation else { throw Problem("No project owner") }
        let receipt = try await result.value()
        try #require(receipt.removed == ["removed"])
        try #require(try store.capture(spec.id, response: nil)?.code == 0)
        for _ in 0..<2 { _ = await observation.read() }
        try #require(await catalog.removals == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func lostRequestAfterPublicationCannotProduceSuccess(changedHeader: Bool) async throws {
        let fault =
            changedHeader
            ? "UPDATE requests SET deadline=deadline+1 WHERE id=NEW.request"
            : "DELETE FROM records WHERE namespace='operation-requests' AND key=NEW.request"
        let expected = changedHeader ? "Operation identity changed" : "Missing operation request"
        let trial = try Evidence.Trial([
            changedHeader
                ? "boundary/executed/admission/changedHeader" : "boundary/executed/admission/lostRequest"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER lose_request AFTER INSERT ON request_receipts WHEN NEW.kind='published' BEGIN
                \(fault);
                END;
                """
            )
        }
        let accepted = AsyncStream<UUID>.makeStream()
        let output = await daemon.handle(
            request(.project(.up, ["app": offline], [])),
            registrations: accepted.continuation
        )
        accepted.continuation.finish()
        var iterator = accepted.stream.makeAsyncIterator()
        let id = try #require(await iterator.next())
        let store = LocalStorage(home: home)
        try #require(output.code == 2 && output.operationID == id)
        try #require(output.stdout.isEmpty && output.stderr.contains(expected))
        try #require(try store.result(id) == nil)
        try #require(throws: Problem.self) { try store.capture(id, response: nil) }
        try #require(try store.operationInventory().issues[id.uuidString] != nil)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func rejectedDownCannotChangeImageJournal(existing: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/imageJournal/\(existing)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let journal = try ImageRemovalJournal(home: home, project: owner.project)
        let original = ImageUse(
            project: owner.project,
            service: "app",
            boot: BootConfig(spec: offline, digest: "superseded", arguments: [])
        )
        let prior: [ImageUse]? = existing ? [original] : nil
        try journal.database.update { rows in
            try rows.put(journal.key, prior)
            try rows.execute(
                """
                CREATE TRIGGER reject BEFORE INSERT ON requests BEGIN
                SELECT RAISE(ABORT,'rejected admission'); END;
                """
            )
        }
        for command in [Request.Command.down([], .all), .project(.down, nil, [])] {
            let result = await daemon.handle(request(command))
            try #require(
                result.code == 1 && result.operationID == nil && result.stderr.contains("rejected admission")
            )
            try #require(try journal.database.read { try $0.get(journal.key) } == prior)
            try #require(try await project.existing("app").state == .running)
        }
        try journal.database.update { try $0.execute("DROP TRIGGER reject") }
        try #require(await daemon.handle(request(.project(.down, nil, []))).code == 0)
        try #require(try journal.database.read { try $0.get(journal.key) } == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func missingDeclarationEvidenceCannotConfirmVacantDown() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/missingRelease"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: ["app"])
        _ = try await project.run(.down, selected: ["app"])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let store = LocalStorage(home: home)
        let id = UUID()
        let plan = OperationRequest(
            id: id,
            input: request(.project(.down, nil, [])),
            action: .down,
            membership: try files.membership(),
            targets: [],
            expires: .distantFuture
        )
        try store.admitVacantSelection(plan)
        let original = try #require(try files.pendingRelease())
        try files.db.update { rows in
            try rows.execute("DELETE FROM records WHERE namespace='request-declarations'")
        }
        let next = try await makeDaemon(runtime)
        try await next.recoverOperations()
        try #require(try store.result(id) == nil)
        try #require(try files.pendingRelease() == original)
        try #require(throws: Problem.self) { try store.capture(id, response: nil) }
        _ = await daemon.review(.retiredNetwork(owner.project, original))
        try #require(try files.pendingRelease() == original)
        try #require(try store.result(id) == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func duplicateImageOwnersCannotBothDeliver() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/sharedRemoval"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let store = LocalStorage(home: home)
        let input = request(.down([], .all))
        let operation = OperationScope(
            id: OperationID(),
            command: CommandPreparation(input, action: .down),
            ticket: try ProjectTicket(input, in: store),
            now: .now
        )
        let spec = try OperationRequest(
            input: input,
            operation: operation,
            action: .down,
            observed: [],
            now: .now
        )
        let permit = try operation.admit(in: store, resources: [], clock: ContinuousClock()).binding(spec)
        let change = try await project.registerChange(.down, selected: [], permit: permit)
        let catalog = RemovalCatalog()
        await catalog.hold()
        let launches = await daemon.launches
        let prepared = PreparedHome(storage: store, projects: [:], inherit: store.startupDecisions)
        let delivery = ImageDelivery(home: prepared, catalog: catalog, launches: launches)
        let first = permit.imageCompletion(using: delivery)
        let second = permit.imageCompletion(using: delivery)
        let other = delivery.completion(for: spec.id, issuer: RemovalIssuer())
        try await #require(throws: Problem.self) { try await other.remove(for: spec.id) }
        try #require(await catalog.removals == 0)
        let registration = ProjectRegistration(owner: .change(project, change), imageRemoval: first)
        let notices = AsyncStream<UUID>.makeStream()
        let work = try await registration.enqueue(
            on: launches.resources,
            ticket: RequestTicket(input: input, operation: operation),
            exclusions: daemon,
            signal: ResourceNotice(spec.id, events: notices.continuation)
        )
        defer { catalog.gate.continuation.finish() }
        try await LifecycleRegressionTests().waitFor("catalog call") { await catalog.removals == 1 }
        try await #require(throws: Problem.self) { try await second.remove(for: spec.id) }
        try #require(try ImageRemovalJournal(home: home, project: owner.project).read().count == 1)
        catalog.gate.continuation.finish()
        guard case .resource(let result) = work else { throw Problem("Missing removal owner") }
        let delivered = try await result.value()
        try #require(delivered.removed == ["removed"])
        try #require(try store.capture(spec.id, response: nil)?.code == 0)
        try #require(await catalog.removals == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test func earlyImageObservation() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/inventory/earlyImage"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let store = LocalStorage(home: home)
        let input = request(.down([], .all))
        let operation = OperationScope(
            id: OperationID(),
            command: CommandPreparation(input, action: .down),
            ticket: try ProjectTicket(input, in: store),
            now: .now
        )
        let spec = try OperationRequest(
            input: input,
            operation: operation,
            action: .down,
            observed: [],
            now: .now
        )
        let permit = try operation.admit(in: store, resources: [], clock: ContinuousClock()).binding(spec)
        let change = try await project.registerChange(.down, selected: [], permit: permit)
        let catalog = RemovalCatalog()

        let launches = await daemon.launches
        let prepared = PreparedHome(storage: store, projects: [:], inherit: store.startupDecisions)
        let delivery = ImageDelivery(home: prepared, catalog: catalog, launches: launches)
        let early = permit.imageCompletion(using: delivery)
        let images = try ImageRemovalJournal(home: home, project: owner.project)
        try #require(try images.read().count == 1)
        try await #require(throws: Problem.self) { try await early.remove(for: spec.id) }
        try #require(await catalog.removals == 0)
        try #require(try images.read().count == 1)

        let registration = ProjectRegistration(owner: .change(project, change), imageRemoval: early)
        let events = AsyncStream<UUID>.makeStream()
        let job = try await registration.enqueue(
            on: launches.resources,
            ticket: RequestTicket(input: input, operation: operation),
            exclusions: daemon,
            signal: ResourceNotice(spec.id, events: events.continuation)
        )
        guard case .resource(let result) = job else { throw Problem("Missing image worker") }
        let final = try await result.value()
        try #require(final.removed == ["removed"])
        try #require(try images.read().isEmpty)
        try #require(await catalog.removals == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func stopAlreadyConfirmedBeforeCommandDelivery(replaced: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/stopReplay/replaced=\(replaced)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        let member = try await project.existing("app")
        let store = LocalStorage(home: home)
        let command = request(.project(.stop, nil, ["app"]))
        let operation = OperationScope(
            id: OperationID(),
            command: CommandPreparation(command, action: .stop),
            ticket: try ProjectTicket(command, in: store),
            now: .now
        )
        let spec = try OperationRequest(
            input: command,
            operation: operation,
            action: .stop,
            observed: ["app"],
            now: .now
        )
        let permit = try operation.admit(in: store, resources: [], clock: ContinuousClock()).binding(spec)
        let change = try await project.registerChange(.stop, selected: ["app"], permit: permit)
        guard case .stop(let admitted) = change.selection else { throw Problem("Missing stop") }

        // Deliver VM retirement first, then replay the admitted group through its normal queue.
        let queue = member.launches.resources
        let stop = try #require(admitted.participants(on: queue).first)
        let first = try await queue.submit(stop, as: stop.key)
        _ = try await first.value()
        try #require(await !member.hasGuest)
        if replaced {
            _ = try await project.run(.start, selected: ["app"])
            try await #require(throws: (any Error).self) { _ = try await admitted.converge() }
            try #require(await member.hasGuest)
            try #require(await runtime.launchRequests == 2)
        } else {
            _ = try await admitted.converge()
            try #require(await runtime.launchRequests == 1)
            let result = try #require(try store.capture(spec.id, response: nil))
            try #require(result.code == 0 && result.outcomes == ["app": .achieved])
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    enum DependencyRecovery: String, CaseIterable {
        case restored, replaced, multiple, rediscovered, selectedAncestor, selectedDirect
    }

    @Test(arguments: DependencyRecovery.allCases)
    func restartKeepsTransitiveDependencies(_ recovery: DependencyRecovery) async throws {
        let suffix: String
        switch recovery {
        case .restored: suffix = "replaced=false"
        case .replaced: suffix = "replaced=true"
        case .multiple, .rediscovered, .selectedAncestor, .selectedDirect: suffix = recovery.rawValue
        }
        let trial = try Evidence.Trial(["boundary/executed/operation/restartClosure/\(suffix)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock(deliverAlarms: false))
        let database = Spec(image: image, command: ["run"], dependsOn: ["base"])
        let dependencies = recovery == .selectedDirect ? ["db", "base"] : ["db"]
        let worker = Spec(image: image, command: ["run"], dependsOn: dependencies)
        var specs = ["app": worker, "db": database, "base": offline]
        let selected: [String]
        switch recovery {
        case .multiple: selected = ["app", "side"]
        case .selectedAncestor, .selectedDirect: selected = ["app", "base"]
        case .restored, .replaced, .rediscovered: selected = ["app"]
        }
        if recovery == .multiple { specs["side"] = offline }
        try #require(await daemon.handle(request(.project(.up, specs, []))).code == 0)
        let db = try await daemon.workspace(owner.project).existing("db")
        let original = try #require(await runtime.guests[db.owner])
        let app = try #require(await runtime.guests[owner])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let before = try #require(try files.membership())
        let baseID = try #require(before["base"].id)
        let dbID = try #require(before["db"].id)
        let store = LocalStorage(home: home)
        await app.pauseBeforeStop {
            await original.exit(0)
            try await LifecycleRegressionTests().waitFor("db exit") { await db.state == .exited }
        }

        let response = await daemon.handle(request(.project(.restart, nil, selected)))
        let id = try #require(response.operationID)
        try #require(response.code == 2)
        let pending = try #require(try store.pendingRequest(id))
        try #require(pending.dependencies(for: "app") == ["db": dbID, "base": baseID])
        let disk = try #require(try files.load()?.id)
        let reason = try #require(try files.restartIntent(disk))
        if recovery != .restored {
            try #require(await daemon.handle(request(.project(.down, nil, ["base"]))).code == 0)
            _ = await daemon.review(.container(owner, disk))
            try #require(try store.result(id)?.outcomes["app"] == .pending)
            try #require(try files.restartIntent(disk) == reason)
            try #require(await daemon.handle(request(.project(.up, specs, ["base"]))).code == 0)
            try #require(try files.membership()?["base"].id != baseID)
        }

        if recovery == .rediscovered {
            await daemon.loseDependencyNotice(owner, disk: disk)
        }
        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        try #require(await daemon.handle(request(.project(.start, nil, ["db"]))).code == 0)
        try #require(await db.containerID == dbID)
        _ = await daemon.review(.container(owner, disk))
        _ = await daemon.review(.home)
        _ = await daemon.reviewHostWork()
        try await daemon.waitForHostIdle()

        if recovery == .restored {
            try #require(await runtime.launchOwners.filter { $0 == owner }.count == 2)
            try #require(try store.result(id)?.code == 0)
        } else {
            let result = try #require(try store.result(id))
            try #require(result.code == 1 && result.outcomes["app"] == .superseded)
            try #require(!result.stderr.contains("Waiting for db"))
            try #require(try store.pendingRequest(id) == nil)
            try #require(try files.restartIntent(disk) == nil)
            try #require(await daemon.hostRetries.entries[owner] == nil)
            try #require(await runtime.launchOwners.filter { $0 == owner }.count == 1)
            for sibling in selected where sibling != "app" {
                try #require(result.outcomes[sibling] == .achieved)
            }
            let stopped = await daemon.handle(request(.project(.stop, nil, ["app"])))
            try #require(stopped.code == 0, "\(stopped.stderr)")
            try #require(try store.result(id) == result)
        }
        try await daemon.shutdown()
        if recovery != .restored {
            let reopened = try await setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
            try #require(await reopened.observeResult(id).code == 1)
            try await reopened.shutdown()
        }
        try trial.finish(.passed)
    }
}
