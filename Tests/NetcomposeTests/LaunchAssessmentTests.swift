import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct StopBeforeClaim: LaunchStore {
    let file: ContainerFiles
    let record: Record

    func reserveLaunch(_ claim: LaunchClaim) throws -> RestartHistory? {
        try file.recordStops([record])
        return try file.reserveLaunch(claim)
    }
}


@Suite(.timeLimit(.minutes(1)))
struct LaunchAssessmentTests {
    private let fixture = RecoveryContractTests()

    @Test func daemonPolicyIsConsumedOnceAcrossCandidates() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/daemonGeneration"])
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        let prepared = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let record = try files.activatedFixture(prepared)
        let clock = ManualClock()
        func deliver(_ scope: LaunchScope) throws {
            let input = try files.launchFixture(.policy)
            let binding = NetworkBinding(input.lease)
            let reservation = try scope.reserve(
                input,
                attempt: binding.id,
                clock: clock,
                command: nil,
                store: files
            )
            try reservation.delivery.begin(binding)
        }
        let daemon = LaunchScope()
        try deliver(daemon)
        let first = try files.restartHistory(record.id)
        try #require(throws: Problem.self) { try deliver(daemon) }
        try #require(try files.restartHistory(record.id) == first)
        try deliver(LaunchScope())
        try #require(try files.restartHistory(record.id).dispatched != first.dispatched)

        var other = try files.launchFixture(.policy)
        let previous = try #require(other.history.dispatched)
        try other.history.exited(previous, code: 1, at: clock.wallNow)
        try #require(LaunchAssessment(other, at: clock.now).results[.intent] == .blocked)
        try trial.finish(.passed)
    }

    @Test func unknownReplacementCannotBypassPolicy() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/unknownPolicy"])
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let prepared = try await files.prepare(runtime.resolve(fixture.offline), runtime: runtime)
        _ = try files.activatedFixture(prepared)
        let previous = UUID()
        var input = try files.launchFixture(.replacement(previous))
        input.history = RestartHistory().resuming(attempt: previous)
        try #require(LaunchAssessment(input, at: .now).results[.intent] == .blocked)
        try trial.finish(.passed)
    }

    /// These are verdicts at the aggregation boundary, not 6,561 reachable VMs.
    @Test func aggregateLaunchVerdicts() throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchAggregate/threeVerdicts"])
        let order: [LaunchCondition] = [
            .intent, .membership, .absence, .dependencies, .storage, .network, .deadline, .budget,
        ]
        try #require(Set(order) == Set(LaunchCondition.allCases))
        let now = ContinuousClock.now
        let disk = ContainerID()
        let exit = UUID()
        var totals = [LaunchConditions.Outcome: Int]()

        for index in 0..<6_561 {
            var digits = index
            var verdicts = [LaunchCondition: LaunchVerdict]()
            var waits = [LaunchCondition: LaunchTrigger]()
            var blocks = Set<LaunchCondition>()
            var deadlines = [ContinuousClock.Instant]()
            for (offset, condition) in order.enumerated() {
                switch digits % 3 {
                case 0: verdicts[condition] = .satisfied
                case 1:
                    let due = now + .seconds(8 - offset)
                    let wake = LaunchTrigger.retry(disk, exit, due)
                    waits[condition] = wake
                    deadlines.append(due)
                    verdicts[condition] = .waiting(wake)
                default:
                    blocks.insert(condition)
                    verdicts[condition] = .blocked
                }
                digits /= 3
            }

            let expiry = now + .seconds(5)
            let result = LaunchConditions(at: now, expiry: expiry) { verdicts[$0]! }
            let expected: LaunchConditions.Outcome =
                blocks.isEmpty ? (waits.isEmpty ? .ready : .waiting) : .blocked
            let next = deadlines.min().map { min(expiry, $0) }
            try #require(result.results == verdicts && result.waiting == waits && result.blocked == blocks)
            try #require(result.outcome == expected && result.nextCheck == next, "Combination \(index)")
            totals[result.outcome, default: 0] += 1
        }
        try #require(totals == [.ready: 1, .waiting: 255, .blocked: 6_305])
        try trial.finish(.passed)
    }

    /// The independent oracle is an explicit list. No mask may lose a second
    /// unmet requirement just because the first one failed.
    @Test func everyCombinationOfLaunchConditions() throws {
        let conditions: [LaunchCondition] = [
            .intent, .membership, .absence, .dependencies, .storage, .network, .deadline, .budget,
        ]
        try #require(Set(conditions) == Set(LaunchCondition.allCases))
        let instant = ContinuousClock.now
        let project = ProjectID()
        let id = ContainerID()
        let db = ContainerID()
        let owner = fixture.owner
        let members = ProjectMembership(id: project, assigned: ["app": id, "db": db])
        let dependencies = LaunchDependencies(["db"], in: members)
        let exit = UUID()
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1), dependsOn: ["db"])
        let record = Record(
            id: id,
            service: "app",
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: nil
        )

        for bits in 0..<256 {
            let trial = try Evidence.Trial(["boundary/constructed/launchConditions/\(bits)"])
            let missing = Set(
                conditions.enumerated().compactMap { index, item in
                    bits & (1 << index) == 0 ? nil : item
                }
            )
            let current = ProjectMembership(
                id: project,
                assigned: [
                    "app": missing.contains(.membership) ? ContainerID() : id,
                    "db": missing.contains(.dependencies) ? ContainerID() : db,
                ]
            )
            let due = missing.contains(.deadline) ? instant + .nanoseconds(1) : instant
            let retry = RestartTicket(container: id, exit: exit, deadline: due)
            let lease = Lease(
                instance: InstanceID(),
                owner: missing.contains(.network) ? Owner(project: "other", service: "app") : owner,
                links: [],
                requests: []
            )
            var history = RestartHistory()
            try history.exited(exit, code: missing.contains(.budget) ? 0 : 1, at: Date())
            let input = LaunchInput(
                owner: owner,
                record: record,
                reason: .retry(retry),
                transaction: nil,
                membership: current,
                dependencies: dependencies,
                lease: lease,
                history: history,
                demand: nil,
                stopping: missing.contains(.intent),
                occupied: missing.contains(.absence),
                disk: missing.contains(.storage) ? ContainerID() : id,
                deadline: nil
            )

            let assessment = LaunchAssessment(input, at: instant)
            try #require(Set(assessment.results.keys) == Set(conditions))
            try #require(Set(assessment.results.filter { $0.value != .satisfied }.keys) == missing)
            var waiting = [LaunchCondition: LaunchTrigger]()
            if missing.contains(.absence) { waiting[.absence] = .absent(id) }
            if missing.contains(.deadline) { waiting[.deadline] = .retry(id, exit, due) }
            try #require(assessment.waiting == waiting)
            try #require(assessment.blocked == missing.subtracting(waiting.keys))
            try #require(assessment.nextCheck == (missing.contains(.deadline) ? due : nil))
            try #require(assessment.ready == (bits == 0))
            try trial.finish(.passed)
        }
    }

    @Test func launchWaitNamesOnlyMissingUIDsAndRetainsOtherConditions() throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/launchClaim/combinedWait",
            "boundary/constructed/launchClaim/waitIdentity",
        ])
        let id = ContainerID()
        let project = ProjectID()
        let db = ContainerID()
        let cache = ContainerID()
        let transaction = TransactionID()
        let spec = Spec(image: fixture.image, command: ["run"], dependsOn: ["db", "cache"])
        let record = Record(
            id: id,
            service: "app",
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: nil
        )
        let members = ProjectMembership(id: project, assigned: ["app": id, "cache": cache, "db": db])
        let now = ContinuousClock.now
        let expiry = now + .seconds(2)
        var input = LaunchInput(
            owner: fixture.owner,
            record: record,
            reason: .requested(transaction),
            transaction: transaction,
            membership: members,
            dependencies: LaunchDependencies(spec.dependsOn, in: members),
            lease: Lease(instance: InstanceID(), owner: fixture.owner, links: [], requests: []),
            history: RestartHistory(),
            demand: .requested(transaction),
            stopping: false,
            occupied: true,
            disk: id,
            deadline: expiry
        )
        let initial = LaunchAssessment(input, at: now)
        try #require(
            initial.waiting == [.absence: .absent(id), .dependencies: .running(["db": db, "cache": cache])]
        )
        try #require(initial.nextCheck == expiry)
        var held = try #require(initial.deferred)
        try #require(held.reason == .requested(transaction) && held.target == id && held.project == project)
        try #require(held.triggers == initial.waiting)
        try #require(held.dependencies == ["cache": cache, "db": db])
        held.recheck(at: expiry - .nanoseconds(1))
        try #require(held.nextCheck == expiry)
        held.recheck(at: expiry)
        try #require(held.nextCheck == nil && held.triggers == initial.waiting)
        input.dependencies = input.dependencies.observing(["cache": cache, "db": ContainerID()])
        let late = LaunchAssessment(input, at: expiry)
        try #require(late.waiting == [.absence: .absent(id), .dependencies: .running(["db": db])])
        try #require(late.nextCheck == nil && late.blocked == [.deadline])
        try #require(late.deferred == nil)
        try #require(throws: Problem.self) { try late.requireReady() }

        let exit = UUID()
        let due = expiry + .seconds(3)
        let ticket = RestartTicket(container: id, exit: exit, deadline: due)
        let job = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        var history = RestartHistory()
        try history.exited(exit, code: 1, at: Date())
        let retry = LaunchInput(
            owner: fixture.owner,
            record: Record(
                id: id,
                service: "app",
                boot: BootConfig(spec: job, digest: "test", arguments: job.command),
                manuallyStopped: false,
                pendingCreation: nil
            ),
            reason: .retry(ticket),
            transaction: nil,
            membership: members,
            dependencies: LaunchDependencies([], in: members),
            lease: input.lease,
            history: history,
            demand: nil,
            stopping: false,
            occupied: true,
            disk: id,
            deadline: expiry
        )
        var waiting = try #require(LaunchAssessment(retry, at: now).deferred)
        try #require(waiting.triggers == [.absence: .absent(id), .deadline: .retry(id, exit, due)])
        try #require(waiting.nextCheck == expiry)
        waiting.recheck(at: expiry)
        try #require(waiting.nextCheck == due && waiting.reason == .retry(ticket))
        try trial.finish(.passed)
    }

    @Test func staleOrDuplicateExitCannotSpendTheBudget() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/recheck"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": spec], selected: [])
        let file = try ContainerFiles(home: home, project: "demo", service: "app", reviewClock: clock)
        let record = try #require(try file.load())
        let guest = try #require(await runtime.current)
        await guest.exit(2)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let prior = try file.restartHistory(record.id)
        let generation = try #require(prior.unconsumed?.generation)
        let ticket = RestartTicket(container: record.id, exit: generation, deadline: clock.now)
        let input = try file.launchFixture(.retry(ticket))

        // Reopen the saved exit without the original timer. Losing the first
        // dispatch reply cannot make the same exit available again.
        await daemon.beginShutdown()
        let scope = LaunchScope()
        func reserve() throws {
            let binding = NetworkBinding(input.lease)
            let slot = try scope.reserve(
                input,
                attempt: binding.id,
                clock: clock,
                command: nil,
                store: file
            )
            try slot.delivery.begin(binding)
        }
        try #require(throws: Problem.self) { try reserve() }
        let early = ManualClock(wallNow: clock.wallNow.addingTimeInterval(60))
        early.advance(by: .seconds(60))
        try #require(throws: Problem.self) {
            _ = try scope.reserve(input, attempt: UUID(), clock: early, command: nil, store: file)
        }
        try #require(try file.restartHistory(record.id).attempts == 0)
        clock.advance(by: .milliseconds(100))
        try reserve()
        try #require(throws: Problem.self) { try reserve() }
        try #require(try file.restartHistory(record.id).attempts == 1)
        let reopened = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
        try await reopened.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == 1)
        try await reopened.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func dependencyBetweenReservationAndDelivery(exit: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/reservedDependency/exit=\(exit)"])
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let workspace = await daemon.workspace("demo")
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        _ = try await workspace.run(.up, specs: ["app": worker, "db": fixture.offline], selected: [])
        _ = try await workspace.run(.stop, selected: ["app"])
        let db = try await workspace.existing("db")
        let original = try #require(await runtime.guests[db.owner])
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let disk = try #require(try file.load()?.id)
        let request = try file.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: file.restartSnapshot(["app": disk])
        )

        let input = try file.launchFixture(.requested(request.id))
        let binding = NetworkBinding(input.lease)
        let scope = LaunchScope()
        let reservation = try scope.reserve(
            input,
            sources: ["db": db.availability],
            attempt: binding.id,
            clock: ContinuousClock(),
            command: nil,
            store: file
        )
        func rows() throws -> [[String]] {
            try file.db.read {
                try $0.select(
                    "SELECT source,state FROM launch_deliveries WHERE attempt=?",
                    [binding.id.uuidString]
                )
            }
        }
        try #require(try rows() == [[request.id.description, "reserved"]])
        try #require(try file.restartIntent(disk) == .dispatched(binding.id))

        if exit {
            await original.exit(0)
            try await LifecycleRegressionTests().waitFor("db exit after reservation") {
                await db.state == .exited
            }
            let wait = try #require(throws: LaunchWait.self) { try reservation.delivery.begin(binding) }
            try #require(wait.missing == ["db"])
            try #require(try rows() == [[request.id.description, "unsent"]])
            try #require(try file.restartIntent(disk) == .requested(request.id))
            try #require(try file.restartHistory(disk) == input.history)
        } else {
            try reservation.delivery.begin(binding)
            try #require(try rows() == [[request.id.description, "started"]])
            try #require(try file.restartIntent(disk) == .dispatched(binding.id))
        }
        try #require(throws: Problem.self) { try reservation.delivery.begin(binding) }
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func staleStopAtWritePreventsReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/stop"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": fixture.offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try file.load())
        let request = try file.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: file.restartSnapshot(["app": record.id])
        )
        let input = try file.launchFixture(.requested(request.id))
        let scope = LaunchScope()
        let clock = ManualClock()
        try #require(LaunchAssessment(input, at: clock.now).ready)

        func dispatch() throws {
            _ = try scope.reserve(
                input,
                attempt: UUID(),
                clock: clock,
                command: nil,
                store: StopBeforeClaim(file: file, record: record)
            )
        }
        try #require(throws: Problem.self) { try dispatch() }
        try #require(try file.interruptedStops() == [record.id])
        try #require(try file.restartIntent(record.id) == nil)
        try #require(try file.restartHistory(record.id).dispatched == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func activationReservationIsBoundToTheOriginalCommand(stopAgain: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/reserve/stopAgain=\(stopAgain)"])
        let home = fixture.home
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": fixture.offline], selected: [])
        _ = try await workspace.run(.stop, selected: [])
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try file.load())
        let request = try file.begin(
            NetworkChange(project: "demo", requests: [:]),
            deleting: [:],
            declaration: nil,
            localTargets: ["app": record.id]
        )
        let input = try file.launchFixture(.start(request.id))
        let clock = ManualClock()
        func reserve(_ attempt: UUID) throws {
            _ = try LaunchScope().reserve(
                input,
                attempt: attempt,
                clock: clock,
                command: nil,
                store: file
            )
        }
        let first = UUID()
        if stopAgain {
            try file.recordStops([record])
        } else {
            try reserve(first)
        }
        try #require(throws: Problem.self) { try reserve(UUID()) }
        let pending = try #require(try file.pendingOperation())
        try #require(pending.launchAttempts?["app"] == (stopAgain ? nil : first))
        try #require(try file.load()?.manuallyStopped == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func deferredOwnerCannotUseAnEarlierAlarm() throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/postponed"])
        let now = ContinuousClock.now
        var authority = RestorationAuthority()
        let attempt = authority.begin(ContainerID(), afterDaemonRestart: true)
        let submitted = [fixture.owner: attempt]
        var retries = HostRetries()
        retries.schedule(submitted, at: now)
        let due = now + .seconds(90)
        try #require(retries.select(submitted, at: due)[fixture.owner] == attempt)
        retries.postpone(submitted, at: due)
        try #require(retries.select(submitted, at: due)[fixture.owner] == nil)
        try #require(retries.select(submitted, at: due + .seconds(90))[fixture.owner] == attempt)
        retries.cancel(fixture.owner)
        try #require(retries.select(submitted, at: due + .seconds(91))[fixture.owner] == nil)
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func completedStopCannotAuthorizeAnInternalRestart(admitted: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let stop = try await send(.project(.stop, nil, ["app"]), to: daemon)
        let id = try #require(stop.operationID)
        try await daemon.shutdown()

        let files = try app
        let record = try #require(try files.load())
        try #require(record.manuallyStopped)
        try #require(try files.pendingStop(for: record) == nil)
        if admitted {
            // Internal replacements also lack a CLI request pointer, but
            // they acquired a new head independently of the completed stop.
            _ = try files.acceptRestart(
                NetworkChange(project: "demo", requests: [:]),
                expecting: files.restartSnapshot(["app": record.id])
            )
            _ = try files.restorationMembership(for: record)
        } else {
            var intent = try #require(try files.db.read { try $0.get(files.index) })
            let head = try #require(intent.head)
            try #require(head.restartRequest == nil && intent.restart == nil)
            intent.restart = .requested(head.operation)
            try files.db.update { try $0.put(files.index, intent) }
            try #require(throws: Problem.self) { _ = try files.restartSnapshot(["app": record.id]) }
            try #require(throws: Problem.self) { _ = try files.restorationMembership(for: record) }
            try #require(throws: Problem.self) {
                _ = try files.recordLaunch(record.id, request: head.operation, attempt: UUID())
            }
        }

        let runtime = FakeRuntime()
        let reopened = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await reopened.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launchRequests == (admitted ? 1 : 0))
        try #require(try files.load()?.manuallyStopped == !admitted)
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .achieved])
        try await reopened.shutdown()
    }

    @Test(arguments: [29, 30, 31])
    func replacementDeadlineDuringOldVMStop(seconds: Int) async throws {
        let trial = try Evidence.Trial(["boundary/executed/launchClaim/stopDeadline/\(seconds)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.observeStop { clock.advance(by: .seconds(seconds)) }
        let reply = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        let id = try #require(reply.operationID)
        let store = LocalStorage(home: home)
        let disk = try #require(try app.load()?.id)
        let launched = seconds < 30
        let result = try #require(try store.result(id))
        try #require(reply.code == (launched ? 0 : 1))
        try #require(result.outcomes == ["app": launched ? .achieved : .failed])
        try #require(try app.restartIntent(disk) == nil)
        try #require(try store.pendingRequest(id) == nil)
        try #require(await runtime.launchRequests == (launched ? 2 : 1))
        await daemon.beginShutdown()
        if !launched {
            // A stale backup of just the demand must not resurrect a
            // terminal operation after the original candidate disappears.
            let files = try app
            let current = try #require(try files.db.read { try $0.get(files.index) })
            var stale = current
            let head = try #require(stale.head)
            try #require(head.restartRequest == id)
            stale.restart = .requested(head.operation)
            try files.db.update { try $0.put(files.index, stale) }
            let record = try #require(try files.load())
            try #require(throws: Problem.self) { _ = try files.restorationMembership(for: record) }
            stale.head?.restartRequest = nil
            try files.db.update { try $0.put(files.index, stale) }
            try #require(throws: Problem.self) { _ = try files.restorationMembership(for: record) }
            try files.db.update { try $0.put(files.index, current) }
        }
        let reopened = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
        try await reopened.restore(StartupCleanup.run(in: home))
        try #require(try store.result(id) == result)
        try #require(await runtime.launchRequests == (launched ? 2 : 1))
        try await reopened.shutdown()
        try trial.finish(.passed)
    }

    @Test func cleanShutdownPreservesAcceptedDependencyWait() async throws {
        let rule = "boundary/executed/launchClaim/shutdownDependencyWait"
        let trial = try Evidence.Trial([rule])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["a": fixture.offline, "app": worker, "db": fixture.offline]
        try await send(.project(.up, specs, []), to: daemon)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let database = try await daemon.workspace("demo").existing("db")
        // Lose db after acceptance and before app can be dispatched,
        // regardless of which independent service starts first.
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.pauseBeforeStop {
            await db.exit(0)
            try await waitFor("db exit before replacement") { await database.state == .exited }
        }
        let response = await daemon.handle(fixture.request(.project(.restart, nil, ["a", "app"])))
        try #require(response.code == 2)
        let store = LocalStorage(home: home)
        let id = try #require(response.operationID)
        let disk = try #require(try app.load()?.id)
        let pending = try #require(try app.restartIntent(disk))
        try await daemon.shutdown()
        try #require(try app.restartIntent(disk) == pending)
        try #require(throws: Problem.self) { _ = try app.restartSnapshot(["app": disk]) }
        try #require(try store.result(id)?.outcomes == ["a": .achieved, "app": .pending])
        clock.advance(by: .seconds(90))
        let next = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try await send(.project(.start, nil, ["db"]), to: next)
        try await waitFor("original request completed") { try store.result(id)?.code == 0 }
        try #require(try store.result(id)?.outcomes == ["a": .achieved, "app": .achieved])
        try #require(await runtime.launchOwners.filter { $0 == fixture.owner }.count == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func manualDependencyRecoveryWakesOriginalRequest(networkOutage: Bool) async throws {
        let trial = try Evidence.Trial([
            networkOutage
                ? "boundary/executed/launchClaim/dependencyWakeDuringOutage"
                : "boundary/executed/launchClaim/dependencyWake"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = AdmissionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let first = try await fixture.setup(runtime)
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        var specs = ["app": worker, "db": fixture.offline]
        if networkOutage {
            specs["web"] = Spec(
                image: fixture.image,
                command: ["run"],
                restart: .always,
                networks: fixture.connected.networks
            )
        }
        try await send(.project(.up, specs, []), to: first)
        try await first.shutdown()

        let file = try app
        let restartTarget = try #require(try file.load()?.id)
        let restart = try file.acceptRestart(
            NetworkChange(project: "demo", requests: [:]),
            expecting: file.restartSnapshot(["app": restartTarget])
        )
        let clock = ManualClock(deliverAlarms: !networkOutage)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        if networkOutage { await peer.set(.busy) }
        try await next.restore(StartupCleanup.run(in: home))
        let workerVM = try await next.workspace("demo").existing("app")
        try #require(try await workerVM.pendingRestart() == .requested(restart.id))
        try #require(await runtime.launchRequests == specs.count)
        if networkOutage { await peer.set(.offline) }
        try await send(.project(.start, nil, ["db"]), to: next)
        if networkOutage {
            // Both retries are due. Only web needs a network session.
            let web = Owner(project: "demo", service: "web")
            let before = try #require(await next.hostRetries.entries[web])
            clock.advance(by: .seconds(90))
            _ = await next.review(.home)
            let deferred = try #require(await next.hostRetries.entries[web])
            try #require(deferred.attempt == before.attempt && deferred.final == before.final)
            try #require(deferred.deadline == clock.now + .seconds(90))
            try await waitFor("local owner released while networking is offline") {
                await next.hostRetries.owners == [web]
            }
            try #require(try file.allocationWait(restartTarget) == nil)
            await peer.set(.none)
        }
        try await waitFor("dependent restart after manual db start") { await workerVM.state == .running }
        try #require(try await workerVM.pendingRestart() == nil)
        try #require(await runtime.launchRequests == specs.count + 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func explicitRestartRequiresItsRunningDependency() async throws {
        let trial = try Evidence.Trial(["boundary/executed/launchClaim/runningDependency"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        try await send(.project(.up, ["app": worker, "db": fixture.offline], []), to: daemon)
        let initial = try #require(await runtime.guests[fixture.owner])
        try await send(.project(.stop, nil, ["db"]), to: daemon)
        let result = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        try #require(result.code != 0)
        try #require(await initial.code == nil)
        try #require(await runtime.launchRequests == 2)
        try await send(.project(.start, nil, ["db"]), to: daemon)
        try await send(.project(.restart, nil, ["app"]), to: daemon)
        try #require(await runtime.launchRequests == 4)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private func transferWindow(_ clock: ManualClock) throws -> AllocationWindow {
        let store = LocalStorage(home: home, clock: clock)
        let owner = fixture.owner
        let scope = OperationScope(
            id: OperationID(),
            command: CommandPreparation(retrying: owner),
            ticket: try ProjectTicket(restarting: owner, in: store),
            now: clock.now
        )
        let permit = try scope.admit(in: store, resources: [.project(owner.project)], clock: clock)
        return AllocationWindow(clock: clock, command: permit)
    }

    @Test func allocationExpiryChecksJournalAndDelivery() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/continuity/allocationWindow"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)
        let files = try app
        let record = try #require(try files.load())
        let network = NetworkResource(runtime.networks)
        let defined = try await network.reconcile(files.networkDefinition())
        let registration = try #require(defined.registrations[fixture.owner])
        let coordinator = NetworkCoordinator(runtime: runtime)
        let revision = try files.allocationRevision(record.id, matching: nil)
        let clock = ManualClock()
        let expired = try transferWindow(clock)
        clock.advance(by: .seconds(30))
        func reserve(_ window: AllocationWindow) throws -> AllocationReservation {
            try coordinator.reserveAllocation(
                registration,
                for: record,
                in: files,
                revision: revision,
                timing: .launch(window)
            )
        }

        try #require(throws: ExpiredLaunchWindow.self) { try reserve(expired) }
        try #require(try files.pendingNetworkRelease(record.id) == nil)

        let open = try transferWindow(clock)
        let slot = try reserve(open)
        clock.advance(by: .seconds(30))
        await #expect(throws: ExpiredLaunchWindow.self) {
            _ = try await slot.acquire(previous: [], excluding: [:], using: runtime.networks)
        }
        try #require(try await runtime.networks.perform(.inspect).leases[fixture.owner] == nil)
        try #require(try files.pendingNetworkRelease(record.id) == slot.pending)
        await daemon.beginShutdown()
        try trial.finish(.passed)
    }

    @Test func expiredTransferCannotAdvanceItsLease() async throws {
        try await revokedTransfer(stopped: false)
    }

    @Test func stopRevokesTheTransferWithoutForgettingCleanup() async throws {
        try await revokedTransfer(stopped: true)
    }

    private func revokedTransfer(stopped: Bool) async throws {
        let trial = try Evidence.Trial([
            stopped
                ? "boundary/constructed/continuity/transferStop"
                : "boundary/constructed/continuity/transferWindow"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await waitFor("retired guest") { await member.restartDeadline != nil }
        let files = try app
        let record = try #require(try files.load())
        let snapshot = try await runtime.networks.perform(.inspect)
        let lease = try #require(snapshot.leases[fixture.owner])
        let binding = snapshot.bindings[fixture.owner]
        let transfer = LeaseTransfer(try #require(lease.registration))
        let release = NetworkRelease(lease, binding: binding, transfer: transfer)
        let ordinary = ReturnReservation.begin(release, for: record.id, replacing: nil, clock: clock)
        try #require(throws: Problem.self) { try files.reserveReturn(ordinary) }
        let expired = try transferWindow(clock)
        clock.advance(by: .seconds(30))
        do {
            _ = try await member.reserveTestTransfer(lease, window: expired)
            Issue.record("Expired transfer reserved")
        } catch is ExpiredLaunchWindow {}
        try #require(try files.pendingNetworkRelease(record.id) == nil)

        let window = try transferWindow(clock)
        let reservation = try await member.reserveTestTransfer(lease, window: window)
        let retained = try #require(try files.pendingNetworkRelease(record.id))
        if stopped {
            try files.recordStops([record])
        } else {
            clock.advance(by: .seconds(30))
        }
        do {
            _ = try await member.reserveTestTransfer(
                lease,
                window: try transferWindow(clock)
            )
            Issue.record("Reissued outstanding transfer")
        } catch is OwnershipConflict {}
        do {
            _ = try await reservation.deliver()
            Issue.record("Revoked transfer sent")
        } catch is ExpiredLaunchWindow where !stopped {
        } catch is OwnershipConflict where stopped {}
        try #require(try files.pendingNetworkRelease(record.id) == retained)
        let transferID = try #require(retained.transfer?.operation)
        let persisted = try files.db.read { try $0.get(files.index)?.allocationDispatch }
        try #require(persisted == .unsent(transferID))
        let latest = try await runtime.networks.perform(.inspect)
        try #require(latest.leases[fixture.owner] == lease && latest.bindings[fixture.owner] == binding)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func oneReservationBetweenIndividualAndBatch(stop: Bool) async throws {
        try await claimAllocation(stop: stop, racing: false)
    }

    @Test func concurrentAllocationDriversShareOneStart() async throws {
        try await claimAllocation(stop: false, racing: true)
    }

    private func claimAllocation(stop: Bool, racing: Bool) async throws {
        let trial = try Evidence.Trial([
            racing
                ? "boundary/executed/launchClaim/allocation/concurrent"
                : "boundary/executed/launchClaim/allocation/stop=\(stop)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, []), to: daemon)

        let files = try app
        let record = try #require(try files.load())
        let network = NetworkResource(runtime.networks)
        let defined = try await network.reconcile(files.networkDefinition())
        let registration = try #require(defined.registrations[fixture.owner])
        let coordinator = NetworkCoordinator(runtime: runtime)
        let revision = try files.allocationRevision(record.id, matching: nil)
        let slot = try coordinator.reserveAllocation(
            registration,
            for: record,
            in: files,
            revision: revision,
            timing: .recovery(nil)
        )
        if stop { try files.recordStops([record]) }

        let reserved = try files.db.read { try $0.get(files.index)?.allocationDispatch }
        guard case .reserved(let attempt) = reserved else { throw Problem("Missing allocation token") }
        let batch = AllocationBatch(
            projects: [ProjectSpec(name: "demo", services: ["app": fixture.connected])],
            reservations: [:],
            previous: [:]
        )
        let individual =
            racing
            ? Task { try await slot.acquire(previous: [], excluding: [:], using: runtime.networks) } : nil
        let result = await network.allocate(batch, reservations: [fixture.owner: slot], networkReady: true)
        let outcome = try #require(result[fixture.owner])
        if let individual {
            let direct = try? await individual.value
            let batched = try? outcome.get()
            try #require((direct == nil) != (batched == nil))
            let applied = try await runtime.networks.perform(.inspect)
            try #require(applied.leases[fixture.owner] == (batched ?? direct?.leases[fixture.owner]))
        } else if stop {
            try #require(throws: OwnershipConflict.self) { _ = try outcome.get() }
        } else {
            _ = try outcome.get()
        }
        let before = try await runtime.networks.perform(.inspect)
        try #require((before.leases[fixture.owner] == nil) == stop)
        await #expect(throws: (any Error).self) {
            _ = try await slot.acquire(previous: [], excluding: [:], using: runtime.networks)
        }
        let after = try await runtime.networks.perform(.inspect)
        let disposition = try files.db.read { try $0.get(files.index)?.allocationDispatch }
        try #require(disposition == (stop ? .unsent(attempt) : .started(attempt)))
        try #require(before.leases == after.leases)
        try #require(try files.pendingNetworkRelease(record.id) == slot.pending)
        await daemon.beginShutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [Action.up, .restart])
    func dependencyExitClosesDispatchBeforeVMRetirement(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/launch/retiringDependency/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let spec = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["db": fixture.offline, "app": spec]
        try await send(.project(.up, specs, action == .up ? ["db"] : []), to: daemon)

        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let member = try await daemon.workspace("demo").existing("db")
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await db.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in release.stream {}
        }
        let exit: @Sendable () async -> Void = {
            await db.exit(23)
            for await _ in entered.stream {}
        }
        if action == .restart {
            let app = try #require(await runtime.guests[fixture.owner])
            await app.pauseBeforeStop { await exit() }
        } else {
            await exit()
        }

        let command = fixture.request(.project(action, action == .up ? specs : nil, ["app"]))
        let response = await daemon.handle(command)
        try #require(member.availability.available(in: nil) == nil)
        try #require(response.code != 0)
        try #require(
            await runtime.launchOwners.filter { $0 == fixture.owner }.count == (action == .up ? 0 : 1)
        )
        release.continuation.finish()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension Controller {
    fileprivate func reserveTestTransfer(
        _ lease: Lease,
        window: AllocationWindow
    ) throws -> TransferReservation {
        guard !hasGuest, let id = containerID else { throw Problem("Missing retired guest") }
        return try network.reserveTransfer(
            lease,
            after: binding,
            target: id,
            initiator: identity,
            window: window,
            in: networkStore
        )
    }
}
