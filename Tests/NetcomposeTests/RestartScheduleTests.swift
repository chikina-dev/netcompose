import Darwin
import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func unclassifiedPolicyRemainsVisibleUntilResolved(handoff: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/unclassified/\(handoff)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always, dependsOn: ["db"])
        let specs = ["app": worker, "db": fixture.offline]
        try await send(.project(.up, specs, []), to: first)
        let id = try #require(try app.load()?.id)
        try await send(.project(.down, nil, ["db"]), to: first)
        try await send(.project(.up, specs, ["db"]), to: first)
        try await first.shutdown()

        let marker = ShutdownHandoff(home: home)
        if handoff { try marker.record(.guests) }
        let next = Daemon(
            home: home,
            runtime: runtime,
            catalog: await first.catalog,
            clock: ManualClock(deliverAlarms: false)
        )
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        for _ in 0..<2 {
            try #require(await member.needsRestorationReview)
            let status = await next.handle(fixture.request(.health))
            try #require(status.stdout.contains("verify startup restoration"), "\(status.stdout)")
            try #require(status.stdout.contains(id.description))
            try #require(!status.stdout.contains("demo: Healthy"))
            try #require(await next.discoverWork(.memory).contains(.container(fixture.owner, id)))
            for key in await next.discoverWork(.durable) { _ = await next.review(key) }
            _ = await next.review(.home)
            try #require((try marker.pending() != nil) == handoff)
        }
        try #require(await runtime.launchRequests == 3)
        try await send(.project(.stop, nil, ["app"]), to: next)
        try #require(await !member.needsRestorationReview)
        let settled = await next.handle(fixture.request(.health))
        try #require(!settled.stdout.contains("verify startup restoration"))
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func incompleteStartupResumesWhenOriginalBindingReturns() async throws {
        let trial = try Evidence.Trial(["boundary/executed/hostRecovery/originalBinding"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await fixture.setup(runtime)
        let db = Spec(image: fixture.image, command: ["run"], restart: .always)
        let worker = Spec(image: fixture.image, command: ["run"], restart: .always, dependsOn: ["db"])
        try await send(.project(.up, ["app": worker, "db": db], []), to: first)
        try await first.shutdown()

        let file = try app
        let id = try #require(try file.load()?.id)
        let original = try #require(try file.membership()?["db"].id)
        func replaceBinding(with target: ContainerID) throws {
            let affected = try file.db.update { rows in
                try rows.change(
                    "UPDATE launch_dependencies SET dependency_id=? WHERE container_id=? AND service='db'",
                    [target.description, id.description]
                )
            }
            try #require(affected == 1)
        }

        try replaceBinding(with: ContainerID())
        let next = Daemon(
            home: home,
            runtime: runtime,
            catalog: await first.catalog,
            clock: ManualClock(deliverAlarms: false)
        )
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        try #require(await member.needsRestorationReview)
        try #require(await runtime.launchRequests == 3)

        try replaceBinding(with: original)
        for _ in 0..<2 {
            for key in await next.discoverWork(.memory) { _ = await next.review(key) }
            _ = await next.review(.home)
            try await waitFor("original cold policy") { await member.state == .running }
            try #require(await runtime.launchRequests == 4)
            try #require(await !member.needsRestorationReview)
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func retryCannotFollowARecreatedDependencyAfterReopening() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let first = try await fixture.setup(runtime, clock: clock)
        let worker = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1), dependsOn: ["db"])
        let specs = ["app": worker, "db": fixture.offline]
        try await send(.project(.up, specs, []), to: first)
        let files = try app
        let saved = try #require(try files.load())
        let db = try #require(try files.membership()?["db"].id)
        let guest = try #require(await runtime.guests[fixture.owner])
        await guest.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let history = try files.restartHistory(saved.id)
        let exit = try #require(history.unconsumed)
        try await send(.project(.down, nil, ["db"]), to: first)
        try await send(.project(.up, specs, ["db"]), to: first)
        try #require(try files.membership()?["db"].id != db)
        try await send(.project(.stop, nil, ["db"]), to: first)
        await first.beginShutdown()

        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        let member = try await next.workspace("demo").existing("app")
        #expect(await member.nextDeadline == nil)
        clock.advance(by: .seconds(1))
        let ticket = RestartTicket(container: saved.id, exit: exit.generation, deadline: clock.now)
        let input = try files.launchFixture(.retry(ticket))
        // Even a newly synthesized proposal based on today's bindings cannot
        // spend an exit that was recorded against the original db.
        try #require(LaunchAssessment(input, at: clock.now).ready)
        func reserve() throws {
            _ = try LaunchScope().reserve(input, attempt: UUID(), clock: clock, command: nil, store: files)
        }
        #expect(throws: Problem.self) { try reserve() }
        #expect(try files.restartHistory(saved.id) == history)
        #expect(await runtime.launchRequests == 3)

        try await send(.project(.up, specs, []), to: next)
        #expect(await runtime.launchRequests == 5)
        let current = try #require(try files.load())
        #expect(try files.restorationMembership(for: current) == files.membership())
        try await next.shutdown()
    }
}


@Suite(.timeLimit(.minutes(1)))
struct RestartScheduleTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let spec = Spec(image: "app", command: ["run"], restart: .onFailure(1))
    private let runtime = FakeRuntime()
    private let clock = ManualClock()

    private func storage() throws -> ContainerFiles {
        try ContainerFiles(home: home, project: "demo", service: "worker", reviewClock: clock)
    }

    private func dispatch(
        _ permit: consuming RestartPermit,
        on node: inout Restart,
        attempt: UUID
    ) throws {
        let input = try storage().launchFixture(permit.reason)
        if case .retry(let ticket) = input.reason, ticket.deadline > clock.now {
            clock.advance(by: ticket.deadline - clock.now)
        }
        let slot = try node.reserve(input, attempt: attempt, scope: LaunchScope(), clock: clock, command: nil)
        try slot.delivery.begin(.fixture(input.lease, attempt: attempt))
    }

    private func scheduled(
        losingExitReplyAfter delay: Duration? = nil
    ) async throws -> (Restart, RestartTicket) {
        let files = try storage()
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let owner = try files.activatedFixture(pending)
        var node: Restart
        if let delay {
            node = Restart(
                store: LostHistoryReply(files: files, afterExitCommit: { clock.advance(by: delay) })
            )
        } else {
            node = Restart(store: files)
        }
        node.bind(owner, history: RestartHistory())
        let exit = GuestExit(generation: UUID(), code: 1, error: nil, observedAt: Date(), endedAt: clock.now)
        try files.db.update { rows in
            var intent = try #require(try rows.get(files.index))
            intent.launchGeneration = exit.generation
            try rows.put(files.index, intent)
        }
        try node.receive(exit, for: owner.id)
        let deadline = try #require(try node.persistExit(suppressRetry: false, clock: clock))
        let reservation = node.arm(at: deadline)
        let ticket = try #require(reservation)
        return (node, ticket)
    }


    @Test func lateExitCommitReplyDoesNotPostponeRetry() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/lateExitReply"])
        defer { try? FileManager.default.removeItem(at: home) }
        let due = clock.now + .milliseconds(100)
        let wallDue = clock.wallDeadline(after: .milliseconds(100))
        let (_, ticket) = try await scheduled(losingExitReplyAfter: .seconds(1))
        let saved = try storage().restartHistory(ticket.container)
        try #require(saved.window?.earliest == wallDue)
        try #require(ticket.deadline == due)
        try #require(ticket.deadline < clock.now)
        try trial.finish(.passed)
    }

    @Test func invalidRetryWindowIsRejectedBeforeRestoringTheTimer() async throws {
        let trial = try Evidence.Trial(["boundary/executed/persistence/retryWindow"])
        defer { try? FileManager.default.removeItem(at: home) }
        let (node, ticket) = try await scheduled()
        let files = try storage()
        let original = try #require(try files.db.read { try $0.data(files.index) })
        let record = try #require(try files.load())
        for delay in [31_536_000.0, 1.0e100] {
            try files.db.update { rows in
                _ = try rows.change(
                    """
                    UPDATE records SET value=CAST(json_set(CAST(value AS TEXT),
                        '$.history.window.earliest',CAST(? AS REAL)) AS BLOB)
                    WHERE namespace=? AND key=?
                    """,
                    [
                        String(clock.wallNow.timeIntervalSinceReferenceDate + delay),
                        files.index.namespace, files.index.name,
                    ]
                )
            }
            let reopened = try storage()
            try #require(throws: Problem.self) { try reopened.load() }
            try #require(throws: Problem.self) { try reopened.restartHistory(ticket.container) }
            try #require(throws: Problem.self) { try reopened.restorationMembership(for: record) }
        }
        try files.db.update { rows in
            try rows.write(files.index, original)
            try rows.execute("UPDATE retry_windows SET remaining=2")
        }
        try #require(throws: Problem.self) { try files.load() }
        try files.db.update { try $0.execute("UPDATE retry_windows SET remaining=1") }
        try #require(try files.restartHistory(ticket.container) == node.history)
        try #require(try files.load() == record)
        try #require(try files.db.read { try $0.select("SELECT attempt FROM launch_deliveries").isEmpty })
        try trial.finish(.passed)
    }

    @Test func preparationDelaySurvivesReopeningAndGuardsTheReservation() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        clock.advance(by: ticket.deadline - clock.now)
        node.postpone(ticket, at: clock.now)
        try node.schedulePreparation(ticket, using: clock)
        clock.advance(by: .milliseconds(100))
        let retried = node.arm(at: clock.now)
        let second = try #require(retried)
        node.postpone(second, at: clock.now)
        try node.schedulePreparation(second, using: clock)
        let deadline = clock.wallDeadline(after: .milliseconds(200))

        let reopened = try storage()
        let saved = try reopened.restartHistory(ticket.container)
        #expect(saved.window?.earliest == deadline)
        #expect(saved.window?.remaining == 1)
        var restored = Restart(store: reopened)
        restored.bind(try #require(try reopened.load()), history: saved)
        let due = restored.restorationDeadline(using: clock)
        let current = restored.arm(at: due)
        let reservation = try #require(current)
        clock.advance(by: .milliseconds(100))
        #expect(!restored.due(reservation, at: clock.now))

        // An old wakeup with the latest history passes the in-memory time
        // check but cannot advance the independently stored SQL deadline.
        let early = try reopened.launchFixture(.retry(second))
        try #require(LaunchAssessment(early, at: clock.now).ready)
        func reserve() throws {
            _ = try LaunchScope().reserve(early, attempt: UUID(), clock: clock, command: nil, store: reopened)
        }
        #expect(throws: Problem.self) { try reserve() }
        #expect(try reopened.restartHistory(ticket.container) == saved)
        #expect(try reopened.db.read { try $0.select("SELECT attempt FROM launch_deliveries").isEmpty })

        clock.advance(by: max(.milliseconds(100), due - clock.now))
        guard
            let permission = restored.authorize(
                reservation,
                at: clock.now,
                awaitingCommit: false,
                published: true
            )
        else { throw Problem("Missing restored permission") }
        try dispatch(permission, on: &restored, attempt: UUID())
        #expect(try reopened.restartHistory(ticket.container).attempts == 1)
    }

    @Test func expiredDeliveryRestoresOnlyTheUnsentPolicyReason() async throws {
        try await checkNonDelivery(offline: false)
    }

    @Test func nonDeliveryReceiptSurvivesLossOfHistoryReader() async throws {
        try await checkNonDelivery(offline: true)
    }

    private func checkNonDelivery(offline: Bool) async throws {
        let trial = try Evidence.Trial([
            offline
                ? "boundary/executed/continuity/receiptDuringOutage"
                : "boundary/executed/continuity/expiredDelivery"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        clock.advance(by: ticket.deadline - clock.now)
        guard let permission = node.authorize(ticket, at: clock.now, awaitingCommit: false, published: true)
        else { throw Problem("Missing policy reason") }
        let file = try storage()
        let input = try file.launchFixture(permission.reason)
        let owner = input.owner
        let store = LocalStorage(home: home, clock: clock)
        let scope = OperationScope(
            id: OperationID(),
            command: CommandPreparation(retrying: owner),
            ticket: try ProjectTicket(restarting: owner, in: store),
            now: clock.now
        )
        defer { scope.finish() }
        let permit = try scope.admit(in: store, resources: [.project(owner.project)], clock: clock)
        let binding = NetworkBinding(input.lease)
        let before = node.history
        let reserved = try node.reserve(
            input,
            attempt: binding.id,
            scope: LaunchScope(),
            clock: clock,
            command: permit
        )
        let delivery = reserved.delivery
        try #require(try file.restartHistory(ticket.container).attempts == 1)

        clock.advance(by: .seconds(30))
        let expired = try #require(throws: ExpiredRetryAdmission.self) { try delivery.begin(binding) }
        try #require(expired.ticket == ticket)
        try #require(try file.restartHistory(ticket.container) == before)
        try #require(throws: Problem.self) { try delivery.begin(binding) }
        let database = home.appendingPathComponent("metadata.db")
        let hidden = home.appendingPathComponent("metadata.hidden")
        if offline {
            try FileManager.default.moveItem(at: database, to: hidden)
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false)
            try #require(throws: (any Error).self) { try file.restartHistory(ticket.container) }
        }
        let restored = try #require(delivery.closeIfUnsent())
        node.reconcileNonDelivery(restored)
        if offline {
            try FileManager.default.removeItem(at: database)
            try FileManager.default.moveItem(at: hidden, to: database)
        }
        try #require(node.history == before)
        try #require(try file.restartHistory(ticket.container) == before)
        let unconsumed = node.preparationFailed(ticket)
        try #require(unconsumed)
        let next = node.arm(at: max(ticket.deadline, clock.now))
        let fresh = try #require(next)
        try #require(fresh != ticket && fresh.exit == ticket.exit && fresh.deadline == clock.now)
        try trial.finish(.passed)
    }

    @Test func confirmedNonDeliveryRestoresExactlyOneRetry() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/launchClaim/refundRetry"])
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        let files = try storage()
        clock.advance(by: ticket.deadline - clock.now)
        guard let permission = node.authorize(ticket, at: clock.now, awaitingCommit: false, published: true)
        else { throw Problem("Missing retry") }
        let input = try files.launchFixture(permission.reason)
        let prior = node.history
        let first = NetworkBinding(input.lease)
        let scope = LaunchScope()
        let reserved = try node.reserve(input, attempt: first.id, scope: scope, clock: clock, command: nil)
        try #require(try files.restartHistory(ticket.container).attempts == 1)
        scope.close()
        let delivery = reserved.delivery
        try #require(throws: CancellationError.self) { try delivery.begin(first) }
        node.reconcileNonDelivery(try #require(delivery.closeIfUnsent()))
        try #require(node.history == prior)
        try #require(try files.restartHistory(ticket.container) == prior)
        let restoredBudget = try files.db.read { try $0.select("SELECT remaining FROM retry_windows") }
        try #require(restoredBudget == [["1"]])
        let second = NetworkBinding(input.lease)
        let next = try node.reserve(
            input,
            attempt: second.id,
            scope: LaunchScope(),
            clock: clock,
            command: nil
        )
        try next.delivery.begin(second)
        try #require(throws: Problem.self) { try delivery.begin(first) }
        try #require(try files.restartHistory(ticket.container).dispatched == second.id)
        let consumed = try files.db.read { try $0.select("SELECT remaining FROM retry_windows") }
        try #require(consumed == [["0"]])
        let observations = try files.db.read {
            try $0.select("SELECT state FROM launch_deliveries WHERE reason='retry' ORDER BY rowid")
        }
        try #require(observations == [["unsent"], ["started"]])
        try trial.finish(.passed)
    }

    @Test func preparationDelayAndItsSqlGuardCommitTogether() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        let files = try storage()
        clock.advance(by: ticket.deadline - clock.now)
        let prior = node.history
        let fault = try WriteInterruption(restartHistoryIn: home, service: files.service)
        node.postpone(ticket, at: clock.now)
        #expect(throws: (any Error).self) { try node.schedulePreparation(ticket, using: clock) }
        try fault.remove()
        #expect(node.wakeup?.deadline == clock.now + .milliseconds(100))
        #expect(try files.restartHistory(ticket.container) == prior)

        var restored = Restart(store: LostHistoryReply(files: files))
        restored.bind(try #require(try files.load()), history: prior)
        let retried = restored.arm(at: clock.now)
        let current = try #require(retried)
        restored.postpone(current, at: clock.now)
        try restored.schedulePreparation(current, using: clock)
        #expect(restored.wakeup?.deadline == clock.now + .milliseconds(100))
        #expect(restored.history.window?.earliest == clock.wallDeadline(after: .milliseconds(100)))
        #expect(try files.restartHistory(ticket.container) == restored.history)
    }


    @Test(arguments: [1, 2])
    func lostPostponementAndReadbackKeepOneRetry(unavailableReads: Int) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/continuity/postponeReadback/\(unavailableReads)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let (original, ticket) = try await scheduled()
        let files = try storage()
        clock.advance(by: ticket.deadline - clock.now)
        let remaining = Mutex(unavailableReads)
        var node = Restart(
            store: LostHistoryReply(
                files: files,
                beforeRead: {
                    try remaining.withLock { count in
                        if count > 0 {
                            count -= 1
                            throw LostHistoryReply.Interrupted()
                        }
                    }
                },
                loseDispatchReply: false
            )
        )
        node.bind(try #require(try files.load()), history: original.history)
        let reservation = node.arm(at: clock.now)
        let retry = try #require(reservation)
        node.postpone(retry, at: clock.now)
        try #require(throws: LostHistoryReply.Interrupted.self) {
            try node.schedulePreparation(retry, using: clock)
        }
        let saved = try files.restartHistory(ticket.container)
        try #require(saved != node.history && saved.attempts == 0)
        try #require(saved.unconsumed?.generation == ticket.exit)

        for observation in 1...unavailableReads {
            let due = try #require(node.wakeup?.deadline)
            try node.resumePreparation(retry, using: clock)
            try #require(node.wakeup?.deadline == due && clock.now < due)
            clock.advance(by: due - clock.now)
            if observation < unavailableReads {
                try #require(throws: LostHistoryReply.Interrupted.self) {
                    try node.resumePreparation(retry, using: clock)
                }
            } else {
                try node.resumePreparation(retry, using: clock)
            }
        }
        let resumed = try #require(node.schedule.deadline)
        try #require(node.history == saved)
        clock.advance(by: resumed - clock.now)
        guard case .waiting(let current) = node.schedule,
            let permit = node.authorize(current, at: clock.now, awaitingCommit: false, published: true)
        else { throw Problem("Missing postponed dispatch") }
        let generation = UUID()
        try dispatch(permit, on: &node, attempt: generation)
        try node.resumePreparation(retry, using: clock)
        let delivered = try files.restartHistory(ticket.container)
        try #require(delivered.attempts == 1 && delivered.dispatched == generation)
        try #require(!node.isScheduled)
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func shutdownReconcilesUnacknowledgedRetry(postponed: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/constructed/continuity/exitBeforeShutdown/\(postponed)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let owner = try files.activatedFixture(pending)
        let failRead = Mutex(false)
        var node = Restart(
            store: LostHistoryReply(
                files: files,
                beforeRead: {
                    try failRead.withLock { pending in
                        if pending {
                            pending = false
                            throw LostHistoryReply.Interrupted()
                        }
                    }
                }
            )
        )
        node.bind(owner, history: RestartHistory())
        let exit = GuestExit(generation: UUID(), code: 7, error: nil, observedAt: Date(), endedAt: clock.now)
        try files.db.update { rows in
            var intent = try #require(try rows.get(files.index))
            intent.launchGeneration = exit.generation
            try rows.put(files.index, intent)
        }
        try node.receive(exit, for: owner.id)
        if postponed {
            let deadline = try #require(try node.persistExit(suppressRetry: false, clock: clock))
            let issued = node.arm(at: deadline)
            let ticket = try #require(issued)
            clock.advance(by: deadline - clock.now)
            node.postpone(ticket, at: clock.now)
            failRead.withLock { $0 = true }
            try #require(throws: LostHistoryReply.Interrupted.self) {
                try node.schedulePreparation(ticket, using: clock)
            }
        } else {
            failRead.withLock { $0 = true }
            try #require(throws: LostHistoryReply.Interrupted.self) {
                _ = try node.persistExit(suppressRetry: false, clock: clock)
            }
        }

        let saved = try files.restartHistory(owner.id)
        try #require(saved != node.history && saved.unconsumed?.generation == exit.generation)
        try node.flushOnShutdown()
        try node.cancelOnShutdown()
        let restored = try storage().restartHistory(owner.id)
        try #require(restored.unconsumed == nil && restored.lastExit == saved.lastExit)
        try #require(restored.attempts == 0 && restored.window == saved.window)
        try #require(node.wakeup == nil)
        try trial.finish(.passed)
    }

    @Test func onlyAnAuthorizedRetryFormsTheAutomaticLaunchCase() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        guard
            let permission = node.authorize(
                ticket,
                at: ticket.deadline,
                awaitingCommit: false,
                published: true
            )
        else { throw Problem("Missing permission") }

        let dispatch = Controller.LaunchDispatch.retry(permission)
        let kinds = [
            Controller.LaunchDispatch.activation(nil).kind, dispatch.kind,
            Controller.LaunchDispatch.replacement(UUID()).kind,
        ]
        #expect(Set(kinds) == Set(Controller.LaunchDispatch.Kind.allCases))
    }

    @Test(arguments: [-1, 0, 1])
    func onlyTheCurrentDueReservationCanDispatch(offset: Int) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        let now = ticket.deadline + .nanoseconds(offset)
        let duplicate = RestartTicket(
            container: ticket.container,
            exit: ticket.exit,
            deadline: ticket.deadline
        )
        #expect(!node.due(duplicate, at: now))
        #expect(node.due(ticket, at: now) == (offset >= 0))
        #expect(node.confirmed(at: now) == nil)

        guard
            let permission = node.authorize(
                ticket,
                at: now,
                awaitingCommit: false,
                published: true
            )
        else {
            #expect(offset < 0)
            #expect(node.schedule.kind == .waiting)
            return
        }
        #expect(offset >= 0)
        #expect(!node.due(ticket, at: now))
        try dispatch(permission, on: &node, attempt: UUID())
        #expect(node.schedule.kind == .idle)
        #expect(node.history.attempts == 1)
        #expect(try storage().restartHistory(ticket.container) == node.history)
    }

    @Test(arguments: [false, true])
    func deferredLaunchRequiresReconciliationAndCanBeRevoked(cancel: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var (node, ticket) = try await scheduled()
        let now = ticket.deadline
        if node.authorize(ticket, at: now, awaitingCommit: true, published: true) != nil {
            Issue.record("Dispatched during publication")
        }
        #expect(node.schedule.kind == .deferred)
        if node.authorize(ticket, at: now, awaitingCommit: false, published: true) != nil {
            Issue.record("Duplicate notification resumed a deferred exit")
        }
        let requeued = node.confirmed(at: now)
        let resumed = try #require(requeued)
        #expect(resumed != ticket)
        #expect(!node.due(ticket, at: now))
        guard
            let permission = node.authorize(
                resumed,
                at: now,
                awaitingCommit: false,
                published: true
            )
        else { throw Problem("Missing restart permission") }
        #expect(node.schedule.kind == .preparing)
        if cancel { node.invalidate() }
        do {
            try dispatch(permission, on: &node, attempt: UUID())
            #expect(!cancel)
        } catch is Problem {
            #expect(cancel)
        }
        #expect(node.history.attempts == (cancel ? 0 : 1))
        #expect(node.schedule.kind == .idle)
    }


    @Test func unboundClockCannotDispatchWithoutAdmission() async throws {
        let trial = try Evidence.Trial(["boundary/executed/restart/unbound -> preserve until routed"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let scope = LaunchScope()
        let app = try Controller(
            storage: files,
            runtime: runtime,
            launches: scope,
            clock: clock
        )
        try await app.apply(.up, spec: spec)
        let id = try #require(try files.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        let deadline = clock.now + .milliseconds(100)
        try await LifecycleRegressionTests().waitFor("unrouted restart") {
            await app.nextDeadline == deadline
        }
        clock.advance(by: .milliseconds(100))
        let ticket = try #require(await app.reviewDeadlines(for: id))
        try #require(clock.pending == 0)
        try #require(await runtime.launchRequests == 1)
        try #require(try files.restartHistory(id).attempts == 0)
        try #require(await app.status.restartPending)

        await FixtureDeadlines.admit(app, ticket: ticket, home: home)
        try await Controller.withMutations([app]) { _ in () }
        try #require(await runtime.launchRequests == 2)
        try #require(try files.restartHistory(id).attempts == 1)
        try await app.shutdown()
        try trial.finish(.passed)
    }


    @Test func abortedUpRearmsTheSameExitWithoutReusingItsNotice() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let launches = LaunchScope()
        let (stream, sink) = AsyncStream<RestartTicket>.makeStream()
        defer { sink.finish() }
        var events = stream.makeAsyncIterator()
        let files = try storage()
        let app = try Controller(files: files, runtime: runtime, launches: launches, clock: clock) {
            _,
            ticket in
            sink.yield(ticket)
        }
        try await app.apply(.up, spec: spec)
        let first = try #require(await runtime.current)
        await first.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        let old = try #require(await events.next())

        await runtime.rejectLaunch(true)
        await #expect(throws: Problem.self) { try await app.apply(.up, spec: spec) }
        await runtime.rejectLaunch(false)
        let current = try #require(await events.next())
        #expect(old.exit == current.exit && old.deadline == current.deadline && old != current)

        await FixtureDeadlines.admit(app, ticket: old, home: home)
        #expect(try files.restartHistory(old.container).attempts == 0)
        #expect(await app.status.restartPending)
        await FixtureDeadlines.admit(app, ticket: current, home: home)
        await FixtureDeadlines.admit(app, ticket: current, home: home)
        #expect(try files.restartHistory(current.container).attempts == 1)
        #expect(await runtime.launches == 2)
        #expect(await app.state == .running)
        try await app.shutdown()
    }

    @Test func staleRestartCannotConsumeOrCancelASupersedingRequest() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let saved = try files.activatedFixture(pending)
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(change, deleting: [:], declaration: nil, restarting: [saved.service: saved.id])
        let stale = TransactionID()
        let app = try Controller(files: files, runtime: runtime)
        try await Controller.withMutations([app]) { slots in
            try await app.skipRestart(stale, using: slots.permit(for: app))
        }
        #expect(throws: Problem.self) { try files.recordLaunch(saved.id, request: stale, attempt: UUID()) }
        #expect(throws: Problem.self) {
            try files.settleRestart(.init(target: saved.id, expected: .requested(stale)))
        }
        #expect(try files.restartIntent(saved.id) == .requested(change.id))
        #expect(try files.restartHistory(saved.id) == RestartHistory())
    }

    @Test func lostCommitRepliesCannotRearmAConsumedExit() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let owner = try files.activatedFixture(pending)
        var node = Restart(store: LostHistoryReply(files: files))
        node.bind(owner, history: RestartHistory())

        let exit = GuestExit(generation: UUID(), code: 1, error: nil, observedAt: Date(), endedAt: clock.now)
        try files.db.update { rows in
            var intent = try #require(try rows.get(files.index))
            intent.launchGeneration = exit.generation
            try rows.put(files.index, intent)
        }
        try node.receive(exit, for: owner.id)
        let deadline = try #require(try node.persistExit(suppressRetry: false, clock: clock))
        let reservation = node.arm(at: deadline)
        let ticket = try #require(reservation)
        guard
            let permission = node.authorize(
                ticket,
                at: ticket.deadline,
                awaitingCommit: false,
                published: true
            )
        else { throw Problem("Missing dispatch authority") }
        let attempt = UUID()
        do {
            try dispatch(permission, on: &node, attempt: attempt)
            Issue.record("Expected lost dispatch reply")
        } catch is LostHistoryReply.Interrupted {}

        let deferred = node.preparationFailed(ticket)
        #expect(!deferred)
        #expect(node.schedule.kind == .idle)
        #expect(node.history.dispatched == attempt)
        #expect(node.history.attempts == 1)
        #expect(try files.restartHistory(owner.id) == node.history)
        let duplicate = node.arm(at: clock.now)
        #expect(duplicate == nil)
    }

    @Test func policyLaunchHasADurableGenerationBeforeEnteringTheFactory() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let original = try Controller(files: files, runtime: runtime)
        try await original.apply(.up, spec: Spec(image: "app", command: ["run"], restart: .always))
        try await original.apply(.stop)
        try await original.shutdown()
        let saved = try #require(try files.load())

        let next = try Controller(files: files, runtime: runtime)
        await runtime.pauseNextLaunch()
        let work = Task { try await next.restoreFixture() }
        try await runtime.waitForLaunch()
        let pending = try files.restartHistory(saved.id)
        #expect(try files.load()?.manuallyStopped == true)
        await runtime.resumeLaunch()
        try await work.value
        #expect(pending.dispatched != nil)
        #expect(pending.dispatched == (await next.interfaceSnapshot)?.0)
        #expect(pending.attempts == 0)
        #expect(try files.restartHistory(saved.id) == pending)
        try await next.shutdown()
    }
}


/// Fault injection wraps the actual SQLite commit. Only the reply is lost.
private struct LostHistoryReply: RestartStore {
    struct Interrupted: Error {}
    let files: ContainerFiles
    var afterExitCommit: @Sendable () -> Void = {}
    var beforeRead: @Sendable () throws -> Void = {}
    var loseDispatchReply = true

    func saveExit(_ update: ObservedExit) throws -> RestartHistory {
        _ = try files.saveExit(update)
        afterExitCommit()
        throw Interrupted()
    }

    func handoffExit(_ update: ObservedExit) throws { try files.handoffExit(update) }

    func updateRestart(_ edit: RestartEdit) throws {
        try files.updateRestart(edit)
        throw Interrupted()
    }

    func restartHistory(_ id: ContainerID) throws -> RestartHistory {
        try beforeRead()
        return try files.restartHistory(id)
    }
    func restartIntent(_ id: ContainerID) throws -> RestartIntent? { try files.restartIntent(id) }
    func failedBeforeReplacement(_ id: ContainerID) throws -> Bool { try files.failedBeforeReplacement(id) }
    func reserveLaunch(_ claim: LaunchClaim) throws -> RestartHistory? {
        let history = try files.reserveLaunch(claim)
        if loseDispatchReply { throw Interrupted() }
        return history
    }
    func supersedeIfReplaced(_ settlement: RestartSettlement) throws -> Bool {
        try files.supersedeIfReplaced(settlement)
    }

    func settleRestart(_ settlement: RestartSettlement) throws {
        try files.settleRestart(settlement)
    }
}


extension RestartScheduleTests {
    enum LaunchInterruption: CaseIterable, Sendable { case writerReturns, dispatchFails, cleanupNoticeLost }

    @Test(arguments: LaunchInterruption.allCases)
    func independentLaunchReobservesResourcesAfterLostNotice(_ interruption: LaunchInterruption) async throws
    {
        let writerReturns = interruption == .writerReturns
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let app = try Controller(storage: files, runtime: runtime, launches: LaunchScope(), clock: clock)
        let connected = Spec(
            image: "app",
            command: ["run"],
            restart: .onFailure(1),
            networks: RecoveryContractTests().connected.networks
        )
        try await app.apply(.up, spec: connected)
        let record = try #require(try files.load())
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        let deadline = clock.now + .milliseconds(100)
        try await LifecycleRegressionTests().waitFor("independent restart") {
            await app.nextDeadline == deadline
        }
        clock.advance(by: .milliseconds(100))
        let ticket = try #require(await app.reviewDeadlines(for: record.id))
        let store = LocalStorage(home: home)
        let scope = OperationScope(
            id: OperationID(),
            command: CommandPreparation(retrying: app.owner),
            ticket: try ProjectTicket(restarting: app.owner, in: store),
            now: clock.now
        )
        defer { scope.finish() }
        let permit = try scope.admit(in: store, resources: [.project(app.owner.project)], clock: clock)
        let demand = try await Controller.withMutations([app]) { slots in
            try await app.policyDemand(ticket, command: permit, using: slots.permit(for: app))
        }
        let request = try #require(demand)
        var inventory = IndependentLaunch(app, request)
        let allocation = try #require(try await inventory.nextProposal())
        try #require(allocation.kind == .allocation)
        try await inventory.apply(allocation)
        let attached = try #require(try files.heldAllocation(record.id))

        // Lose the queue after the transfer. Re-observing the attachment
        // must not advance its registration or consume the exit again.
        inventory = IndependentLaunch(app, request)
        try await inventory.apply(allocation)
        try #require(try files.heldAllocation(record.id) == attached)
        let disk = try #require(try await inventory.nextProposal())
        try #require(disk.kind == .disk)
        try await inventory.apply(disk)
        let vm = try #require(try await inventory.nextProposal())
        try #require(vm.kind == .container)

        let path = try files.directory(for: record).appendingPathComponent("rootfs.ext4")
        let writer = try FileHandle(forUpdating: path)
        defer { try? writer.close() }
        if writerReturns {
            var lock = flock()
            lock.l_type = Int16(F_WRLCK)
            lock.l_whence = Int16(SEEK_SET)
            let locked = fcntl(writer.fileDescriptor, F_OFD_SETLK, &lock)
            try #require(locked == 0)
        } else {
            await runtime.rejectLaunch(true)
        }
        try await inventory.apply(vm)
        try #require(await runtime.launchRequests == (writerReturns ? 1 : 2))
        try #require(try files.restartHistory(record.id).attempts == (writerReturns ? 0 : 1))
        try #require(try files.heldAllocation(record.id) == attached)
        let cleanup = try #require(try await inventory.nextProposal())
        try #require(cleanup.kind == .allocation)
        try #require(await app.hasPendingRelease)
        if interruption == .cleanupNoticeLost {
            try await app.rearmPendingWork(for: record.id)
            let pending = try #require(try files.pendingNetworkRelease(record.id))
            try #require(pending.attempts == 0)
            clock.advance(by: .seconds(1))
            _ = await app.reviewDeadlines(for: record.id)
            try #require(try files.heldAllocation(record.id) == nil)
        }
        try await inventory.apply(cleanup)
        try #require(try await inventory.nextProposal() == nil)
        try #require(try files.heldAllocation(record.id) == nil)
        try #require(try await runtime.networkService.perform(.inspect).leases[app.owner] == nil)
        let result = Result { try inventory.resolve() }
        guard case .failure = result else { throw Problem("Expected a failed independent launch") }
        try await Controller.withMutations([app]) { slots in
            try await app.retryObserved(ticket, result: result, using: slots.permit(for: app))
        }
        try writer.close()
        try await app.shutdown()
    }
}


extension RestartScheduleTests {
    @Test(arguments: IndependentLaunchCut.allCases, [false, true])
    func abandonIndependentDemand(_ cut: IndependentLaunchCut, stop: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/independent/\(cut.rawValue)/stop=\(stop)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        let app = try Controller(storage: files, runtime: runtime, launches: LaunchScope(), clock: clock)
        let connected = Spec(
            image: "app",
            command: ["run"],
            restart: .onFailure(1),
            networks: RecoveryContractTests().connected.networks
        )
        try await app.apply(.up, spec: connected)
        let id = try #require(try files.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await LifecycleRegressionTests().waitFor("published retry") {
            await app.hasRestartDeadline
        }
        clock.advance(by: .milliseconds(100))
        let original = try #require(await app.reviewDeadlines(for: id))

        func admission() throws -> (OperationScope, CommandPermit) {
            let store = LocalStorage(home: home, clock: clock)
            let operation = OperationScope(
                id: OperationID(),
                command: CommandPreparation(retrying: app.owner),
                ticket: try ProjectTicket(restarting: app.owner, in: store),
                now: clock.now
            )
            return try (
                operation,
                operation.admit(
                    in: store,
                    resources: [.project(app.owner.project)],
                    clock: clock
                )
            )
        }

        // Nothing escapes this scope, including the original command,
        // declaration, in-flight key and every read receipt.
        do {
            let (operation, permit) = try admission()
            defer { operation.finish() }
            let claimed = try await Controller.withMutations([app]) { slots in
                try await app.policyDemand(original, command: permit, using: slots.permit(for: app))
            }
            var launch = IndependentLaunch(app, try #require(claimed))
            let inputs: [LaunchResource] =
                switch cut {
                case .admitted: []
                case .attached: [.allocation]
                case .verified: [.allocation, .disk]
                case .dispatched: [.allocation, .disk, .container]
                }
            for resource in inputs {
                let key = try #require(try await launch.nextProposal())
                try #require(key.kind == resource)
                try await launch.apply(key)
            }
        }

        let before = try #require(try files.heldAllocation(id))
        try #require(await runtime.launchRequests == (cut == .dispatched ? 2 : 1))
        if stop { try await app.apply(.stop) }
        try await app.rearmPendingWork(for: id)
        let retry = await app.reviewDeadlines(for: id)
        if stop || cut == .dispatched {
            try #require(retry == nil)
        } else {
            let fresh = try #require(retry)
            try #require(fresh != original && fresh.exit == original.exit)
            let (operation, permit) = try admission()
            defer { operation.finish() }
            await PolicyLaunch.retry(app, ticket: fresh, command: permit)
            try #require(await app.hasGuest)
            if cut != .admitted { try #require(try files.heldAllocation(id) == before) }
        }
        let expected = stop && cut != .dispatched ? 1 : 2
        try #require(await runtime.launchRequests == expected)
        try #require(try files.restartHistory(id).attempts == expected - 1)
        try #require(await app.reviewDeadlines(for: id) == nil)
        try await app.shutdown()
        try trial.finish(.passed)
    }
}
