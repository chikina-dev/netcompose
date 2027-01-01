import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

// Runtime-only test doubles have no database. Production stores must implement
// both steps of the handoff in their own module.
extension LaunchStore {
    func beginDelivery(_ claim: LaunchClaim) throws { try claim.checkDelivery(in: claim.membership) }
    func closeUndelivered(_ claim: LaunchClaim) throws -> NonDelivery { .recorded }
}


@Suite(.serialized)
struct AdmissionDispatchTests {
    enum Interruption: CaseIterable {
        case none, stop, quarantine, close, replacedHead, resolvedDemand, expire, abandoned
    }


    @Test func coldScanRetiresOnlyTheOriginalReservation() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/reservationAbsence"])
        let fixture = RecoveryContractTests()
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let up = fixture.request(.project(.up, ["app": fixture.offline, "peer": fixture.offline], []))
        try #require(await first.handle(up).code == 0)
        try await first.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let original = try #require(try files.load()?.id)
        let change = try files.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: files.restartSnapshot(["app": original])
        )
        let input = try files.launchFixture(.requested(change.id))
        let binding = NetworkBinding(input.lease)
        let reservation = try LaunchScope().reserve(
            input,
            attempt: binding.id,
            clock: ManualClock(),
            command: nil,
            store: files
        )
        let delivery = reservation.delivery
        func evidence() throws -> [[String]] {
            try files.db.read {
                try $0.select(
                    """
                    SELECT state,coalesce(absence_epoch,'') FROM launch_deliveries
                    WHERE attempt=? AND container_id=? AND source=?
                    """,
                    [binding.id.uuidString, original.description, change.id.description]
                )
            }
        }
        try #require(try evidence() == [["reserved", ""]])
        try StartupCleanup.run(in: home)
        let absent = try evidence()
        let epoch = try #require(absent.first?.last)
        try #require(UUID(uuidString: epoch) != nil && absent == [["reserved", epoch]])
        try #require(throws: Problem.self) { try delivery.begin(binding) }
        try #require(delivery.closeIfUnsent() == nil)
        try #require(try evidence() == absent)
        try #require(try files.restartIntent(original) == .dispatched(binding.id))

        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 2)
        try #require(await next.handle(fixture.request(.project(.down, nil, ["app"]))).code == 0)
        try #require(await next.handle(up).code == 0)
        let replacement = try #require(try files.load()?.id)
        try #require(replacement != original)
        let store = LocalStorage(home: home)
        let owners = try store.durableOwners()
        try #require(owners.issues.isEmpty && owners.containers[fixture.owner] == [replacement])
        try #require(await next.handle(fixture.request(.project(.down, nil, []))).code == 0)
        let retired = try store.durableOwners()
        try #require(retired.issues.isEmpty && retired.containers.isEmpty)
        try #require(try evidence() == absent)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: Interruption.allCases)
    func revalidatesAfterReservation(_ interruption: Interruption) async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let initial = try await files.prepare(runtime.resolve(fixture.offline), runtime: runtime)
        let record = try files.activatedFixture(initial)
        let clock = ManualClock()
        let request = fixture.request(.project(.restart, nil, ["app"]))
        let store = LocalStorage(home: fixture.home)
        let scope = OperationScope(
            id: OperationID(),
            command: CommandPreparation(request, action: .restart),
            ticket: try ProjectTicket(request, in: store),
            now: clock.now
        )
        let permit = try scope.admit(in: store, resources: [.project("demo")], clock: clock)
        let snapshot = try files.restartSnapshot(["app": record.id])
        let transaction = try permit.acceptRestart(snapshot) {
            try files.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: snapshot)
        }
        let input = try files.launchFixture(.requested(transaction.id))
        let binding = NetworkBinding(input.lease)
        let launches = LaunchScope()
        let reservation = try launches.reserve(
            input,
            attempt: binding.id,
            clock: clock,
            command: permit,
            store: files
        )
        var controller = ControllerLifecycle(.available(input.record))
        let permission = try controller.reserve(binding.id)
        let dispatch = try controller.dispatch(permission, with: reservation)

        switch interruption {
        case .none, .abandoned: break
        case .stop: #expect(!scope.revoke(stopping: ["app"]))
        case .quarantine: launches.isolation["demo"] = .shared(Problem("Unverified project"))
        case .close: launches.close()
        case .replacedHead: try files.recordStops([input.record])
        case .resolvedDemand:
            try files.settleRestart(.init(target: record.id, expected: .dispatched(binding.id)))
        case .expire: clock.advance(by: .seconds(30))
        }

        if interruption == .abandoned {
            try controller.cancelBeforeDelivery(dispatch.generation)
            _ = consume dispatch
        } else {
            let machine = ContainerRuntime(container: record.id, factory: runtime, clock: clock)
            let answer = try await machine.launch(
                dispatch,
                directory: LaunchDirectory { try files.directory(for: record) },
                binding: binding,
                publication: LaunchPublication(BatchPublication(transaction: TransactionID()))
            )
            switch answer {
            case .absent(let receipt, _):
                try controller.failedLaunch(receipt)
                #expect(interruption != .none)
            case .running(let session, _):
                #expect(interruption == .none)
                _ = try await session.retire()
            case .blocked: Issue.record("Unexpected retained guest")
            }
        }

        #expect(await runtime.launchRequests == (interruption == .none ? 1 : 0))
        let states = try files.db.read { rows in
            try rows.select("SELECT state FROM launch_deliveries WHERE attempt=?", [binding.id.uuidString])
        }
        #expect(states == [[interruption == .none ? "started" : "unsent"]])
        switch interruption {
        case .replacedHead, .resolvedDemand:
            #expect(try files.restartIntent(record.id) == nil)
        case .none:
            #expect(try files.restartIntent(record.id) == .dispatched(binding.id))
        case .close, .quarantine, .abandoned:
            let reopened = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
            #expect(try reopened.restartIntent(record.id) == .requested(transaction.id))
            let next = NetworkBinding(input.lease)
            let retry = try LaunchScope().reserve(
                input,
                attempt: next.id,
                clock: clock,
                command: nil,
                store: reopened
            )
            try retry.delivery.begin(next)
            #expect(try reopened.restartIntent(record.id) == .dispatched(next.id))
            let evidence = try reopened.db.read {
                try $0.select("SELECT state FROM launch_deliveries WHERE reason='restart' ORDER BY rowid")
            }
            #expect(evidence == [["unsent"], ["started"]])
        case .stop, .expire:
            // These interventions are scoped to the command, without a
            // durable successor. The candidate owner settles the rejection.
            break
        }
    }

    @Test func delayedAdmissionCannotWriteAfterItsDeadline() throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock()
        let request = fixture.request(.project(.up, ["app": fixture.offline], []))
        let store = LocalStorage(home: fixture.home)
        let scope = OperationScope(
            id: OperationID(),
            command: CommandPreparation(request, action: .up),
            ticket: try ProjectTicket(request, in: store),
            now: clock.now
        )
        let permit = try scope.admit(in: store, resources: [.project("demo")], clock: clock)
        clock.advance(by: .seconds(30))
        #expect(throws: Problem.self) {
            try permit.acceptCandidate {
                Issue.record("Expired command reached the write transaction")
                return NetworkChange(project: "demo", requests: [:])
            }
        }

        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let expired = OperationRequest(
            id: permit.id.value,
            input: request,
            action: .up,
            membership: nil,
            targets: ["app"],
            expires: .distantPast
        )
        #expect(throws: Problem.self) {
            try files.db.update { try files.admit(expired, in: $0) }
        }
        #expect(try store.pendingRequest(expired.id) == nil)
    }

    @Test func persistedRetryBudgetGuardsTheWriteIndependentlyOfThePlanner() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let clock = ManualClock()
        let files = try ContainerFiles(
            home: fixture.home,
            project: "demo",
            service: "app",
            reviewClock: clock
        )
        let runtime = FakeRuntime()
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let initial = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let record = try files.activatedFixture(initial)

        let exit = GuestExit(
            generation: UUID(),
            code: 1,
            error: nil,
            observedAt: clock.wallNow,
            endedAt: clock.now
        )
        try files.db.update { rows in
            var intent = try #require(try rows.get(files.index))
            intent.launchGeneration = exit.generation
            try rows.put(files.index, intent)
        }
        var node = Restart(store: files)
        node.bind(record, history: RestartHistory())
        try node.receive(exit, for: record.id)
        let deadline = try #require(try node.persistExit(suppressRetry: false, clock: clock))
        clock.advance(by: clock.now.duration(to: deadline))
        let ticket = RestartTicket(container: record.id, exit: exit.generation, deadline: clock.now)
        let input = try files.launchFixture(.retry(ticket))
        try #require(LaunchAssessment(input, at: clock.now).ready)
        try files.db.update { rows in
            try rows.execute("UPDATE retry_windows SET remaining=0")
        }

        func reserve() throws {
            _ = try LaunchScope().reserve(input, attempt: UUID(), clock: clock, command: nil, store: files)
        }
        #expect(throws: Problem.self) { try reserve() }
        #expect(try files.restartHistory(record.id).attempts == 0)
        #expect(throws: Problem.self) { try files.load() }
        #expect(throws: Problem.self) { try files.restorationMembership(for: record) }
        #expect(try files.db.read { try $0.select("SELECT attempt FROM launch_deliveries").isEmpty })
    }

    @Test(arguments: [false, true])
    func removalClaimsTheEntireGroupBeforeAnyMemberStops(pauseAfterFirstFence: Bool) async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let disks = try ["app", "db"].map {
            try ContainerFiles(home: fixture.home, project: "demo", service: $0)
        }
        let launches = LaunchScope()
        let members = try disks.map { try Controller(files: $0, runtime: runtime, launches: launches) }
        for member in members { try await member.apply(.up, spec: fixture.offline) }
        let original = try disks[0].db.read { rows in try disks.map { try rows.get($0.index) } }

        func submit() async throws -> AdmittedSelection {
            try await Controller.withMutations(members) { slots in
                var work = [Work]()
                for member in members {
                    let item = try await member.memberDemand(
                        .down,
                        spec: nil,
                        using: slots.permit(for: member)
                    )
                    work.append(try #require(item))
                }
                return try await ProjectResources.submit(work, networks: runtime.networks)
            }
        }

        try disks[0].db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER reject_group BEFORE INSERT ON operation_participants
                WHEN EXISTS(SELECT 1 FROM operation_participants WHERE operation_id=NEW.operation_id)
                BEGIN SELECT RAISE(ABORT, 'abort removal registration'); END;
                """
            )
        }
        await #expect(throws: (any Error).self) { _ = try await submit() }
        let afterRollback = try disks[0].db.read { rows in try disks.map { try rows.get($0.index) } }
        #expect(afterRollback == original)
        for member in members { #expect(await member.state == .running) }

        try disks[0].db.update { try $0.execute("DROP TRIGGER reject_group") }
        let candidate = try await submit()
        guard case .project(let project) = candidate else { throw Problem("Missing down") }
        for disk in disks {
            let intent = try #require(try disk.db.read { try $0.get(disk.index) })
            #expect(intent.head?.operation == project.transaction)
            #expect(!intent.manuallyStopped)
        }
        #expect(try disks[0].interruptedStops().isEmpty)
        for member in members { #expect(await member.state == .running) }

        if pauseAfterFirstFence {
            let trial = try Evidence.Trial(["boundary/executed/execution/firstRemovalFence"])
            var inventory = try CandidateInventory(project)
            let tx = project.transaction
            try await inventory.apply(.network(tx))
            for member in members { try #require(await member.state == .running) }
            let app = try #require(try project.snapshot().status.members["app"]?.target)
            try await inventory.apply(.container(tx, app))
            try #require(try disks[0].load()?.manuallyStopped == true)
            try #require(try disks[1].load()?.manuallyStopped == true)
            for disk in disks {
                let record = try #require(try disk.load())
                let saved = try #require(try disk.pendingStopGroup(for: record))
                try #require(saved.group == tx && saved.members.count == members.count)
            }
            for member in members {
                try #require(await member.state == .stopping)
                try #require(member.availability.available(in: nil) == nil)
                try #require(await member.hasGuest)
            }
            try trial.finish(.passed)
        }
        _ = try await candidate.result()
        for disk in disks { #expect(try disk.load() == nil) }
    }

    @Test(arguments: [false, true], [false, true])
    func isolatedStopKeepsItsOriginalRequest(missing: Bool, cold: Bool) async throws {
        try await checkIsolatedStop(missing: missing, cold: cold)
    }


    private func checkIsolatedStop(missing: Bool, cold: Bool) async throws {
        let fixture = RecoveryContractTests()
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        let service = Spec(image: fixture.image, command: ["run"], restart: .unlessStopped)
        let spec = ["app": service, "worker": service]
        let created = await first.handle(fixture.request(.project(.up, spec, [])))
        try #require(created.code == 0)
        try await first.shutdown()

        let app = try ContainerFiles(home: home, project: "demo", service: "app")
        let prior = try #require(try app.db.read { try $0.get(app.index) })
        let damaged: Data? = missing ? nil : Data()
        try app.db.update { try $0.write(app.index, damaged) }
        let store = LocalStorage(home: home)
        let runtime = FakeRuntime()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: ManualClock())
        try await daemon.restore(StartupCleanup.run(in: home))
        let worker = try #require(await runtime.guests[Owner(project: "demo", service: "worker")])
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, [])))
        try #require(stop.code == 2)
        try #require(await worker.code == 0)
        let id = try #require(stop.operationID)
        try #require(try store.result(id)?.outcomes == ["app": .pending, "worker": .achieved])
        try #require(try app.db.read { try $0.data(app.index) } == damaged)
        let group = try #require(
            try app.db.read {
                try $0.select(
                    "SELECT candidate FROM request_members WHERE request=? AND service='app' AND disk=?",
                    [id.uuidString, prior.id.description]
                ).first?.first
            }
        )
        if cold { try await daemon.shutdown() }
        try app.db.update { rows in
            try rows.put(app.index, prior)
        }
        let selection = ["app": prior.id]
        let stale = try app.restartSnapshot(selection)
        try #require(throws: Problem.self) {
            try app.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: stale)
        }
        let resumed: Daemon
        if cold {
            resumed = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: ManualClock())
            try await resumed.restore(StartupCleanup.run(in: home))
        } else {
            resumed = daemon
            let repair = await resumed.reconcile(.project("demo"))
            try #require(repair.code == 0, "\(repair.stderr)")
        }
        let current = try #require(try app.db.read { try $0.get(app.index) })
        try #require(current.id == prior.id && current.manuallyStopped)
        try #require(current.commandRevision == prior.commandRevision + 1)
        try #require(current.head?.operation.description == group)
        try #require(await runtime.launchRequests == 1)
        try #require(try store.result(id)?.outcomes == ["app": .achieved, "worker": .achieved])
        try #require(try store.result(id)?.code == 0)
        try #require(try app.verifiedStops() == nil)
        try #require(throws: Problem.self) {
            try app.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: stale)
        }
        try await resumed.shutdown()
    }

    @Test func deferredStopRejectsStaleOrUnverifiedOwnership() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let app = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let initial = try await app.prepare(runtime.resolve(fixture.offline), runtime: runtime)
        let record = try app.activatedFixture(initial)
        let membership = try #require(try app.membership())
        let member = try VerifiedStops(targets: ["app": record.id], membership: membership)
        let prior = try #require(try app.db.read { try $0.get(app.index) })
        let config = try app.directory.appendingPathComponent("config.json")
        let configData = try Data(contentsOf: config)
        try app.db.update { try $0.put(app.index, nil) }
        let store = LocalStorage(home: fixture.home)
        func stop() throws -> (UUID, TransactionID) {
            let request = OperationRequest(
                id: UUID(),
                input: fixture.request(.project(.stop, nil, ["app"])),
                action: .stop,
                membership: membership,
                targets: ["app"],
                expires: .distantFuture
            )
            let group = try app.recordStops([], including: member, request: request)
            try #require(try store.capture(request.id, response: nil)?.outcomes == ["app": .pending])
            return (request.id, group.group)
        }

        let (old, _) = try stop()
        let (latest, group) = try stop()
        try #require(try store.result(old)?.outcomes == ["app": .superseded])
        try app.db.update { try $0.put(app.index, prior) }
        try Data().write(to: config)
        try #require(try store.repair(project: "demo", services: ["app"]) == ["app"])
        try #require(try app.db.read { try $0.get(app.index) } == prior)
        try configData.write(to: config)

        func replaceDiskWitness(_ id: ContainerID) throws {
            try app.db.update { rows in
                let changed = try rows.change(
                    "UPDATE request_members SET disk=? WHERE request=? AND service='app'",
                    [id.description, latest.uuidString]
                )
                try #require(changed == 1)
            }
        }
        try replaceDiskWitness(ContainerID())
        try #require(try store.repair(project: "demo", services: ["app"]) == ["app"])
        try #require(try app.db.read { try $0.get(app.index) } == prior)
        try replaceDiskWitness(prior.id)
        try #require(try store.repair(project: "demo", services: ["app"]).isEmpty)
        let current = try #require(try app.db.read { try $0.get(app.index) })
        try #require(current.head?.operation == group)
        try #require(current.manuallyStopped)
        try #require(try store.result(latest)?.outcomes == ["app": .pending])
        try #require(try store.result(old)?.outcomes == ["app": .superseded])
    }

    @Test(arguments: [Action.stop, .down])
    func vacantTargetIsResolvedAtAdmission(_ action: Action) async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let created = await daemon.handle(fixture.request(.project(.up, ["app": fixture.offline], [])))
        try #require(created.code == 0)
        let answer = await daemon.handle(fixture.request(.project(action, nil, ["app", "missing"])))
        #expect(answer.code == 0)
        let id = try #require(answer.operationID)
        let result = try #require(try LocalStorage(home: fixture.home).result(id))
        #expect(result.outcomes == ["app": .achieved, "missing": .achieved])
        try await daemon.shutdown()
    }
}
