import Domain
import Foundation
import LocalAPI
import Session
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct ImageOperation: ImageService {
    let clock: ManualClock
    var crash: URL?
    var observeAdmission: (@Sendable () throws -> Void)?
    var afterInventory: (@Sendable ([ImageUse]) throws -> Void)?

    func recover() async throws {}
    func list() async throws -> [String] { [] }
    func load(_ url: URL, bootstrap: Bool) async throws -> [String] { [] }
    func adoptLegacyTags(_ uses: [ImageUse]) async throws {
        try afterInventory?(uses)
    }

    func prepare(_ project: ProjectSpec, intent: ImageIntent, selected: [String]) async throws -> [String] {
        try observeAdmission?()
        clock.advance(by: .seconds(31))
        try observeAdmission?()
        return ["prepared"]
    }

    func remove(_ permission: consuming ImageRemovalPermit) async throws -> [String] {
        guard permission.targets.count == 1 else { throw Problem("Unexpected selection") }
        if let crash { try terminateWriter(at: "before removal", witness: crash) }
        return ["removed"]
    }
}


extension RecoveryContractTests {
    @Test func imageWorkDoesNotConsumeTheAdmissionWait() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/imageTime"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let storage = LocalStorage(home: home)
        let originalDeadline = clock.wallNow.addingTimeInterval(30)
        let catalog = ImageOperation(
            clock: clock,
            observeAdmission: {
                let operation = try #require(try file.pendingOperation())
                let id = try #require(operation.intent?.operation)
                let request = try #require(try storage.pendingRequest(id))
                try #require(request.expires == originalDeadline)
                let current = try file.candidate(operation.change.id)
                try #require(current.intent.needsImages)
                try #require(current.keys.filter(current.enables) == [.project(operation.change.id)])
                try #require(try file.load() == nil)
            }
        )
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let definition = ProjectSpec(name: "demo", services: ["app": offline])
        let reply = await daemon.handle(request(.up(definition, selected: [], build: true)))
        try #require(reply.code == 0, "\(reply.stderr)")
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func imageRemovalRequiresItsOwnReceipt(completed: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/removalReceipt/completed=\(completed)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let witness = location.appendingPathComponent("interrupted")
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, completed = completed as Bool, witness = witness as URL] in
            let fixture = RecoveryContractTests()
            let clock = ManualClock()
            let catalog = ImageOperation(clock: clock, crash: completed ? nil : witness)
            let daemon = Daemon(home: location, runtime: FakeRuntime(), catalog: catalog, clock: clock)
            try await daemon.restore(StartupCleanup.run(in: location))
            _ = try await daemon.workspace("demo").run(.up, specs: ["app": fixture.offline], selected: [])
            let database = Database(home: location)
            try database.update { rows in
                try rows.execute(
                    """
                    CREATE TRIGGER interrupt_result BEFORE UPDATE OF terminal ON requests
                    WHEN NEW.terminal=1 BEGIN SELECT RAISE(ABORT,'result interrupted'); END
                    """
                )
            }
            _ = await daemon.handle(fixture.request(.down([], .all)))
            try terminateWriter(at: "after removal", witness: witness)
        }
        let marker = try String(contentsOf: witness, encoding: .utf8)
        try #require(marker == (completed ? "after removal" : "before removal"))
        let store = LocalStorage(home: home)
        let id = try #require(try store.unfinishedRequests().first)
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        try journal.database.update { rows in
            try rows.execute("DROP TRIGGER interrupt_result")
            let saved = try rows.get(journal.key)
            try #require((saved == nil) == completed)
        }

        let daemon = try await setup(FakeRuntime())
        let reply = await daemon.observeResult(id)
        try #require(reply.code == (completed ? 0 : 1))
        try #require(completed || reply.stderr.contains("down --rmi"))
        try #require(try store.result(id)?.outcomes == ["app": .achieved])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension Daemon {
    fileprivate func watchWithoutNotice(_ id: UUID) -> OperationInbox.Subscription {
        inbox.subscribe(id, journal: store)
    }
}

extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func damagedOperationDoesNotHideAnotherRequest(atStartup: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await makeDaemon(runtime)
        let store = LocalStorage(home: home)
        if !atStartup { try await daemon.restore(StartupCleanup.run(in: home)) }

        // Use two real, unfinished receipts. One can settle as soon as
        // the observer reads the evidence captured by admission.
        let healthy = UUID()
        let broken = UUID()
        for id in [healthy, broken] {
            try store.admitVacantSelection(
                OperationRequest(
                    id: id,
                    input: request(.project(.stop, nil, ["absent"])),
                    action: .stop,
                    membership: nil,
                    targets: ["absent"],
                    expires: Date().addingTimeInterval(60)
                )
            )
        }
        let database = Database(home: home)
        let detail = Key<OperationRequest>("operation-requests", broken.uuidString)
        let original = try #require(try database.read { try $0.data(detail) })
        try database.update { rows in
            try rows.write(detail, Data("{}".utf8))
            try rows.execute(
                """
                INSERT INTO requests(id,project,action,deadline) VALUES('invalid-id','demo','stop',1)
                """
            )
        }
        let inventory = try store.operationInventory()
        try #require(inventory.ids == [healthy])
        try #require(Set(inventory.issues.keys) == ["invalid-id", broken.uuidString])
        if atStartup {
            try await daemon.restore(StartupCleanup.run(in: home))
        } else {
            let observer = await daemon.watchWithoutNotice(broken)
            let targets = await daemon.discoverWork(.durable)
            try #require(targets.contains(.operation(healthy)))
            try #require(!targets.contains(.operation(broken)))
            try #require(await !daemon.discoverWork(.memory).contains(.operation(broken)))
            let pending = await observer.read()
            try #require(pending.code == 2 && pending.operationID == broken)
            _ = await daemon.review(.operation(healthy))
        }
        try #require(try store.result(healthy)?.outcomes == ["absent": .achieved])
        try #require(try store.result(broken) == nil)
        let report = await daemon.handle(request(.health))
        try #require(report.stdout.contains("invalid-id"))
        try #require(report.stdout.contains(broken.uuidString))
        try #require(try database.read { try $0.data(detail) } == Data("{}".utf8))

        // Repair only the damaged payload. Its original ID is rediscovered
        // while the unrelated invalid key remains visible.
        try database.update { try $0.write(detail, original) }
        try #require(await daemon.discoverWork(.durable).contains(.operation(broken)))
        _ = await daemon.review(.operation(broken))
        try #require(try store.result(broken)?.outcomes == ["absent": .achieved])
        try #require(try store.operationInventory().issues.keys.sorted() == ["invalid-id"])
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
    }

    @Test func memoryScanReplaysResultForAWaitingReader() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/readerScan"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let output = await daemon.handle(request(.project(.up, ["app": offline], [])))
        let id = try #require(output.operationID)
        let observer = await daemon.watchWithoutNotice(id)
        try #require(await daemon.discoverWork(.memory).contains(.operation(id)))
        _ = await daemon.review(.operation(id))
        try #require(await !daemon.discoverWork(.memory).contains(.operation(id)))
        var events = observer.events.makeAsyncIterator()
        guard case .changed(id) = await events.next() else { throw Problem("No replay") }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private struct KeyedWork: ResourceReconciliation {
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let completed = AsyncStream<Void>.makeStream()
    var count = 0

    func nextProposal() -> Int? { count == 2 ? nil : count }

    mutating func apply(_ index: Int) async throws {
        guard index == count else { throw Problem("Stale delivery") }
        if index == 0 {
            entered.continuation.finish()
            for await _ in release.stream {}
        }
        try Task.checkCancellation()
        count += 1
    }

    func resolve() -> Int {
        completed.continuation.finish()
        return count
    }
}

@Test(.timeLimit(.minutes(1)))
func workOutlivesItsObserversAndCoalescesWakeups() async throws {
    let trial = try Evidence.Trial(["boundary/executed/operation/independentDelivery"])
    let queue = ResourceQueue()
    let first = KeyedWork()
    let key = ResourceQueue.Key.project(TransactionID())
    let receipt = try await queue.submit(first, as: key)
    for await _ in first.entered.stream {}
    defer { first.release.continuation.finish() }

    try await #require(throws: Problem.self) { try await queue.submit(first, as: key) }
    for _ in 0..<10 { await queue.request(key) }
    await queue.rescan()
    let other = KeyedWork()
    let second = try await queue.submit(other, as: .project(TransactionID()))
    other.release.continuation.finish()
    try #require(try await second.value() == 2)

    first.release.continuation.finish()
    for await _ in first.completed.stream {}
    try #require(try await receipt.value() == 2)
    try #require(try await receipt.value() == 2)
    try trial.finish(.passed)
}


private struct VersionReader: ResourceReconciliation {
    let queue: ResourceQueue
    let source: ResourceQueue.Key
    let sampled = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    private(set) var confirmed = false

    func nextProposal() -> ResourceQueue.Key? { confirmed ? nil : source }

    func waiting(for proposal: ResourceQueue.Key) async -> [ResourceQueue.Version] {
        guard let version = await queue.version(of: proposal) else { return [] }
        sampled.continuation.finish()
        for await _ in resume.stream {}
        return [version]
    }

    mutating func apply(_ proposal: ResourceQueue.Key) async throws {
        guard await queue.version(of: proposal) == nil else { throw Problem("Premature delivery") }
        confirmed = true
    }

    func resolve() -> Bool { confirmed }
}

@Test(.timeLimit(.minutes(1)))
func queueDoesNotLoseChangesBeforeSubscription() async throws {
    let trial = try Evidence.Trial(["boundary/executed/operation/waitRegistration"])
    let queue = ResourceQueue()
    let source = ResourceQueue.Key.project(TransactionID())
    let target = ResourceQueue.Key.project(TransactionID())
    let writer = KeyedWork()
    let reader = VersionReader(queue: queue, source: source)
    let first = try await queue.submit(writer, as: source)
    let second = try await queue.submit(reader, as: target)
    for await _ in reader.sampled.stream {}
    await queue.rescan()
    writer.release.continuation.finish()
    try #require(try await first.value() == 2)
    if await second.observation() != nil { throw Problem("Reader already completed") }
    reader.resume.continuation.finish()
    try #require(try await second.value())
    try trial.finish(.passed)
}


@Test(.timeLimit(.minutes(1)))
func completedReceiptDoesNotFollowReusedKey() async throws {
    let trial = try Evidence.Trial(["boundary/executed/operation/reusedDelivery"])
    let queue = ResourceQueue()
    let key = ResourceQueue.Key.project(TransactionID())
    let first = KeyedWork()
    let previous = try await queue.submit(first, as: key)
    first.release.continuation.finish()
    while await !queue.pending([previous]).isEmpty { await Task.yield() }
    let observed = try #require(await previous.observation())
    try #require(try observed.get() == 2)
    try #require(try await previous.value() == 2)

    let successor = KeyedWork()
    let current = try await queue.submit(successor, as: key)
    defer { successor.release.continuation.finish() }
    for await _ in successor.entered.stream {}
    try #require(await queue.pending([previous]).isEmpty)
    try #require(await queue.pending([previous, current]).count == 1)
    try #require(try await previous.value() == 2)
    successor.release.continuation.finish()
    try #require(try await current.value() == 2)
    try trial.finish(.passed)
}


extension RecoveryContractTests {
    @Test func abandonedImageCandidateClosesAfterLostNotifications() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/abandonedImage"])
        defer { try? FileManager.default.removeItem(at: home) }
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let catalog = ImageOperation(
            clock: clock,
            observeAdmission: {
                try file.db.update { rows in
                    try rows.execute(
                        """
                        CREATE TRIGGER IF NOT EXISTS fail_image_save BEFORE INSERT ON records
                        WHEN NEW.namespace='operations' BEGIN SELECT RAISE(ABORT,'image save'); END;
                        CREATE TRIGGER IF NOT EXISTS fail_withdrawal BEFORE UPDATE OF withdrawing ON operations
                        BEGIN SELECT RAISE(ABORT,'withdrawal'); END;
                        """
                    )
                }
            }
        )
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let project = ProjectSpec(name: "demo", services: ["app": offline])
        let reply = await daemon.handle(request(.up(project, selected: [], build: false)))
        try #require(reply.code != 0)
        let id = try #require(reply.operationID)
        let tx = try #require(try file.pendingOperation()?.change.id)
        try #require(try file.candidate(tx).decision == .open)
        try file.db.update { try $0.execute("DROP TRIGGER fail_image_save; DROP TRIGGER fail_withdrawal") }
        await daemon.dropConfirmation(tx)
        let key = ReconciliationTarget.transaction("demo", tx)
        try #require(await daemon.discoverWork(.durable).contains(key))
        let deadline = try #require(await daemon.review(key))
        clock.advance(by: deadline - clock.now)
        _ = await daemon.review(key)
        try #require(try file.pendingOperations().isEmpty)
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .failed])
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func orphanedRestorationIsSettledBeforeRetryingTheSameReason() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/abandonedRestoration"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime()
        let old = try await setup(runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let up = await old.handle(request(.project(.up, ["app": spec], [])))
        try #require(up.code == 0)
        try await old.shutdown()

        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let disk = try #require(try file.load()?.id)
        let prepared = try ServiceHome(home).prepare()
        try file.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER block_observation BEFORE UPDATE OF resource_revision ON operations
                WHEN OLD.resource_revision=0 BEGIN SELECT RAISE(ABORT,'observation lost'); END;
                CREATE TRIGGER block_withdrawal BEFORE UPDATE OF withdrawing ON operations
                BEGIN SELECT RAISE(ABORT,'withdrawal lost'); END;
                """
            )
        }
        let next = Daemon(home: home, runtime: runtime, catalog: await old.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        try file.db.update { try $0.execute("DROP TRIGGER block_observation; DROP TRIGGER block_withdrawal") }
        let abandoned = try #require(try file.pendingOperation())
        let tx = abandoned.change.id
        try #require(abandoned.requestID == nil)
        try #require(try file.candidate(tx).decision == .open)
        try #require(await next.launches.resources.version(of: .project(tx)) == nil)
        try #require(await runtime.launchRequests == 1)

        // Possession of an ordinary read result cannot stand in for a decision.
        let refusal = try Evidence.Trial(["boundary/constructed/recovery/unconfirmedCompletion"])
        try #require(throws: UnknownDecision.self) {
            try Reconciler.finishRecovery([abandoned], confirmation: nil, storage: file)
        }
        try #require(try file.candidate(tx).decision == .open)
        try refusal.finish(.passed)

        let frozen = try Evidence.Trial(["boundary/constructed/recovery/frozenStartup"])
        let inherited = try prepared.startupDecisions.get()[owner.project]
        try #require(inherited?.contains(tx) != true)
        try #require(throws: UnknownDecision.self) {
            try Reconciler.finishRecovery([abandoned], confirmation: nil, storage: file, inherited: inherited)
        }
        try #require(try file.candidate(tx).decision == .open)
        try frozen.finish(.passed)
        await next.dropConfirmation(tx)
        let target = ReconciliationTarget.transaction(owner.project, tx)
        try #require(await next.discoverWork(.durable).contains(target))
        let due = try #require(await next.review(target))
        clock.advance(by: due - clock.now)
        _ = await next.review(target)
        try #require(try !file.pendingOperations().contains { $0.change.id == tx })
        try #require(try file.load()?.id == disk)

        // Hold the live successor while replaying the abandoned transaction
        // and the successor's own deadline. Neither scan may withdraw it.
        await runtime.pauseNextLaunch()
        let retry = Task {
            _ = await next.review(.container(owner, disk))
            _ = await next.review(.home)
        }
        do {
            try await runtime.waitForLaunch()
            let live = try #require(try file.pendingOperation())
            let active = live.change.id
            try #require(active != tx)
            try #require(await next.launches.resources.version(of: .project(active)) != nil)
            try #require(throws: UnknownDecision.self) {
                try Reconciler.finishRecovery([live], confirmation: nil, storage: file)
            }
            _ = await next.review(target)
            _ = await next.review(.transaction(owner.project, active))
            clock.advance(by: .seconds(60))
            _ = await next.review(.transaction(owner.project, active))
            try #require(try file.candidate(active).decision == .open)
            try #require(await !runtime.pausedLaunchWasCancelled)
        } catch {
            await runtime.resumeLaunch()
            await retry.value
            throw error
        }
        await runtime.resumeLaunch()
        await retry.value
        try await next.waitForHostIdle()
        for scan in [InventoryScan.durable, .memory] {
            for key in await next.discoverWork(scan) { _ = await next.review(key) }
        }
        try #require(try file.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 2)
        try #require(try await next.workspace(owner.project).existing(owner.service).state == .running)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test func stopCannotRebaseOnANewerHead() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/staleStopHead"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(.up, specs: ["app": offline], selected: [])
        let store = LocalStorage(home: home)
        let snapshot = try store.stopSnapshot(project: "demo")
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let stale = OperationRequest(
            id: UUID(),
            input: request(.project(.stop, nil, ["app"])),
            action: .stop,
            membership: snapshot.membership,
            targets: ["app"],
            expectedRevisions: snapshot.revisions,
            expires: .distantFuture
        )
        let replacement = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try #require(replacement.code == 0)
        let revision = try store.stopSnapshot(project: "demo").revisions
        try #require(revision != snapshot.revisions)
        try #require(throws: StopSuperseded.self) {
            try files.recordStops([record], including: nil, request: stale)
        }
        try #require(try store.stopSnapshot(project: "demo").revisions == revision)
        try #require(try store.result(stale.id) == nil)
        try #require(await runtime.current?.code == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
