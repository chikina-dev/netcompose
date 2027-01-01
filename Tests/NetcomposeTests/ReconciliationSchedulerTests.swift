import Domain
import Foundation
import LocalAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct ReconciliationSchedulerTests {
    typealias Target = ReconciliationTarget

    @Test(.timeLimit(.minutes(1)), arguments: ScheduleCase.allCases)
    func schedulingContract(_ scenario: ScheduleCase) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        switch scenario {
        case .earliest, .postpone, .remove, .simultaneous, .duringReview, .staleCompletion, .cancelledReview:
            try deadlines(scenario)

        case .priority, .deadline, .independent, .stalled, .progress, .cycle, .duplicate, .limited, .blocked:
            try pass(scenario)

        case .sharedSleep, .lateWake, .concurrentDelivery, .memoryScan, .durableScan, .closed:
            try await deliveries(scenario)

        case .lostRelease, .changedOwner, .busy:
            try await LifecycleRegressionTests().reviewInterruptedRelease(scenario)
        case .confirmation, .changedProject:
            try await LifecycleRegressionTests().reviewCommittedDecision(scenario)
        case .hostWait:
            try await LifecycleRegressionTests().reviewHostWait()
        case .retirement, .exhausted:
            try await RetirementJournalTests().reviewRetirement(scenario)
        }
        try trial.finish(.passed)
    }


    private func deadlines(_ scenario: ScheduleCase) throws {
        let now = ContinuousClock.now
        let later = now + .seconds(5)
        var schedule = Schedule<String>()
        schedule.request("a", at: now)

        switch scenario {
        case .earliest:
            schedule.request("a", at: later)
            schedule.request("a", at: now - .seconds(1))
            try #require(schedule.next == now - .seconds(1))
        case .postpone:
            schedule.replace("a", at: later)
            try #require(schedule.takeDue(at: now).isEmpty)
            try #require(schedule.next == later)
        case .remove:
            schedule.request("b", at: later)
            schedule.replace("a", at: nil)
            try #require(schedule.next == later)
        case .simultaneous:
            schedule.request("b", at: now)
            let due = schedule.takeDue(at: now)
            try #require(Set(due.map(\.key)) == ["a", "b"])
            try #require(schedule.takeDue(at: later).isEmpty)
        case .duringReview, .staleCompletion, .cancelledReview:
            let old = try #require(schedule.takeDue(at: now).first)
            schedule.request("a", at: later)
            try #require(schedule.takeDue(at: later).isEmpty)
            if scenario == .cancelledReview { schedule.replace("a", at: nil) }
            schedule.finish(old, next: now)
            if scenario == .cancelledReview {
                try #require(schedule.next == nil)
                return
            }
            try #require(schedule.next == later)
            if scenario == .staleCompletion {
                let new = try #require(schedule.takeDue(at: later).first)
                schedule.finish(old, next: nil)
                schedule.finish(new, next: later + .seconds(1))
                try #require(schedule.next == later + .seconds(1))
            }
        default: throw Problem("Unexpected deadline case")
        }
    }


    private func pass(_ scenario: ScheduleCase) throws {
        typealias Work = PendingWork<String>
        let now = ContinuousClock.now
        let save = Work(id: "save", priority: .save, readiness: .ready)
        let release = Work(id: "release", priority: .cleanup, readiness: .ready)
        let stop = Work(id: "stop", priority: .stop, readiness: .ready)
        var pass = ReconciliationPass<String>(limit: 2)

        switch scenario {
        case .priority:
            try #require(try pass.next(from: [release, save, stop], at: now) == .perform("stop"))
        case .deadline:
            let delayed = Work(id: "save", priority: .save, readiness: .until(now))
            try #require(try pass.next(from: [delayed], at: now - .nanoseconds(1)) == .wait(now))
            try #require(try pass.next(from: [delayed], at: now) == .perform("save"))
        case .independent:
            let pending = Work(id: "save", priority: .save, readiness: .prerequisite("db"))
            try #require(try pass.next(from: [pending, release], at: now) == .perform("release"))
            try #require(try pass.next(from: [pending], at: now) == .wait(nil))
        case .stalled:
            try #require(try pass.next(from: [save], at: now) == .perform("save"))
            try #require(try pass.next(from: [save, release], at: now) == .perform("release"))
            try #require(try pass.next(from: [save], at: now) == .wait(nil))
            try #require(pass.stalled == ["save"])
        case .progress:
            let detach = Work(id: "detach", priority: .cleanup, readiness: .ready)
            let waiting = Work(id: "release", priority: .cleanup, readiness: .prerequisite("detach"))
            try #require(try pass.next(from: [waiting, detach], at: now) == .perform("detach"))
            try #require(try pass.next(from: [release], at: now) == .perform("release"))
            try #require(try pass.next(from: [], at: now) == .complete)
        case .cycle:
            let a = Work(id: "a", priority: .verify, readiness: .prerequisite("b"))
            let b = Work(id: "b", priority: .verify, readiness: .prerequisite("a"))
            try #require(try pass.next(from: [a, b, release], at: now) == .perform("release"))
            try #require(throws: Problem.self) { try pass.next(from: [a, b], at: now) }
        case .duplicate:
            try #require(throws: Problem.self) { try pass.next(from: [save, save], at: now) }
        case .limited:
            try #require(try pass.next(from: [stop, save, release], at: now) == .perform("stop"))
            try #require(try pass.next(from: [save, release], at: now) == .perform("save"))
            try #require(try pass.next(from: [release], at: now) == .yield)
        case .blocked:
            let exhausted = Work(id: "retry", priority: .launch, readiness: .blocked(Problem("exhausted")))
            let busy = Work(id: "stop", priority: .stop, readiness: .resource)
            try #require(try pass.next(from: [exhausted, busy], at: now) == .wait(nil))
            try #require(pass.blocked["retry"]?.description == "exhausted")
        default: throw Problem("Unexpected reconciliation case")
        }
    }
}


/// The held inspection models a request already delivered to another
/// process. It can complete after its reservation has been replaced.
private actor ReviewLog {
    typealias Target = ReconciliationTarget
    let holdFirst: Bool
    nonisolated let deliveries = AsyncStream<Target>.makeStream()
    private(set) var calls = [Target]()
    private(set) var scans = [InventoryScan]()
    private var held: CheckedContinuation<Void, Never>?

    init(holdFirst: Bool) { self.holdFirst = holdFirst }

    func discover(_ scan: InventoryScan, returning target: Target?) -> Set<Target> {
        scans.append(scan)
        if let target { return [target] }
        return []
    }

    func inspect(_ target: Target, stale: ContinuousClock.Instant) async -> ContinuousClock.Instant? {
        calls.append(target)
        if holdFirst && calls.count == 1 {
            await withCheckedContinuation { continuation in
                held = continuation
                deliveries.continuation.yield(target)
            }
            return stale
        }
        deliveries.continuation.yield(target)
        return nil
    }

    func resume() {
        held?.resume()
        held = nil
    }
}


extension ReconciliationSchedulerTests {
    private func deliveries(_ scenario: ScheduleCase) async throws {
        let clock = ManualClock()
        let scope = TaskScope()
        defer { scope.close() }
        let subject = Target.project("demo", ProjectID())
        let peer = Target.retirement(.sample())
        let log = ReviewLog(holdFirst: scenario == .concurrentDelivery)
        let scheduler = ReconciliationScheduler(
            clock: clock,
            tasks: scope,
            discover: { scan in
                let report = scan == .memory ? scenario == .memoryScan : scenario == .durableScan
                return await log.discover(scan, returning: report ? subject : nil)
            },
            inspect: { target in await log.inspect(target, stale: clock.now + .seconds(99)) }
        )
        let fixture = LifecycleRegressionTests()
        let now = clock.now

        switch scenario {
        case .sharedSleep, .lateWake:
            await scheduler.request(subject, at: now + .seconds(10))
            try await clock.waitForAlarm(in: .seconds(10))
            await scheduler.request(peer, at: now + .seconds(1))
            try await clock.waitForAlarm(in: .seconds(1))
            try await fixture.waitFor("single sleep") { clock.pending == 1 }
            if scenario == .lateWake {
                await scheduler.replace(peer, at: nil)
                try await clock.waitForAlarm(in: .seconds(10))
            }
            clock.advance(by: .seconds(1))
            if scenario == .sharedSleep {
                try await fixture.waitFor("first target") { await log.calls == [peer] }
            }
            try await clock.waitForAlarm(in: .seconds(9))
            clock.advance(by: .seconds(9))
            try await fixture.waitFor("remaining target") { await log.calls.contains(subject) }
            try #require(await log.calls == (scenario == .sharedSleep ? [peer, subject] : [subject]))

        case .concurrentDelivery:
            var delivered = log.deliveries.stream.makeAsyncIterator()
            await scheduler.request(subject)
            do {
                try #require(await delivered.next() == subject)
                try #require(await log.calls == [subject])
                await scheduler.request(subject)
                await scheduler.request(subject)
                await scheduler.request(peer)
                try #require(await delivered.next() == peer)
                try #require(await log.calls == [subject, peer])
            } catch {
                await log.resume()
                throw error
            }
            await log.resume()
            try #require(await delivered.next() == subject)
            try #require(await log.calls == [subject, peer, subject])

        case .memoryScan, .durableScan:
            await scheduler.start()
            try await clock.waitForAlarm(in: .seconds(30))
            // Nothing has been submitted for the subject. Discovery is its only trigger.
            clock.advance(by: scenario == .memoryScan ? .seconds(30) : .seconds(300))
            try await fixture.waitFor("rediscovered target") { await log.calls == [subject] }
            try await fixture.waitFor("memory audit") { await log.scans.contains(.memory) }
            let scans = await log.scans
            try #require(scans.contains(.memory))
            try #require(scans.contains(.durable) == (scenario == .durableScan))
            try await clock.waitForAlarm(in: .seconds(30))

        case .closed:
            await scheduler.start()
            try await clock.waitForAlarm(in: .seconds(30))
            await scope.drain()
            await scheduler.request(subject)
            clock.advance(by: .seconds(300))
            try #require(await log.calls.isEmpty)
            try #require(await log.scans.isEmpty)
        default: throw Problem("Unexpected delivery scenario")
        }
        await scope.drain()
        try #require(clock.pending == 0)
    }
}


extension LifecycleRegressionTests {
    @Test func durableScanRetainsTransactionsAndContainersWithoutReadableMembership() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        await peer.interrupt(.commit)
        let result = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(result.code == 2)
        let files = try app
        let id = try #require(try files.load()?.id)
        let tx = try #require(try files.pendingOperation()?.change.id)
        let metadata = try #require(try files.db.read { try $0.get(files.projectKey) })
        let transaction = ReconciliationTarget.transaction("demo", tx)
        let container = ReconciliationTarget.unverifiedContainer(fixture.owner, id)
        await daemon.dropConfirmation(tx)
        await peer.interrupt(nil)

        try files.db.update { try $0.put(files.projectKey, nil) }
        let targets = await daemon.discoverWork(.durable)
        #expect(targets.contains(transaction))
        #expect(targets.contains(container))
        #expect(targets.contains(.project("demo", metadata.id)))
        _ = await daemon.review(transaction)
        _ = await daemon.review(container)
        #expect(try files.db.read { try $0.get(files.operation)?.change.id } == tx)
        #expect(await daemon.confirmations[tx] == nil)

        try files.db.update { try $0.put(files.projectKey, metadata) }
        _ = await daemon.review(transaction)
        #expect(await daemon.confirmations[tx] != nil)
        clock.advance(by: .seconds(1))
        _ = await daemon.review(transaction)
        #expect(try files.pendingOperations().isEmpty)
        #expect(await runtime.launchRequests == 1)
        try await daemon.shutdown()
    }

    @Test func ownerlessAbortRemainsVisibleWithoutAuthorizingDelivery() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock())
        let files = try app
        let tx = TransactionID()
        try files.db.update { try $0.saveEvidence(files.abortKey, tx) }
        let target = ReconciliationTarget.transaction("demo", tx)
        #expect(await daemon.discoverWork(.durable).contains(target))
        _ = await daemon.review(target)
        #expect(try files.pendingAbort() == tx)
        #expect(await daemon.confirmations[tx] == nil)
        #expect(try await daemon.health().stdout.contains("Missing project for abort"))
        try files.db.update { try $0.saveEvidence(files.abortKey, nil) }
        try await daemon.shutdown()
    }

    fileprivate func reviewInterruptedRelease(_ scenario: ScheduleCase) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let net = RestorationPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: net)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let id = try #require(try app.load()?.id)
        await net.block(.release)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))

        // Drop only the normal wakeup, retaining the real journal and lease.
        let scheduler = try #require(await daemon.reviews)
        await scheduler.replace(.container(fixture.owner, id), at: nil)
        await member.cancelReleaseTimer()
        try await waitFor("lost notification") { clock.pending == 0 }
        let pending = try #require(try app.pendingNetworkRelease(id))
        try #require(pending.attempts == 0)
        try #require(try await net.perform(.inspect).leases[fixture.owner]?.id == pending.allocation)

        if scenario == .changedOwner {
            _ = await daemon.review(.container(fixture.owner, ContainerID()))
            try #require(clock.pending == 0)
            try #require(try app.pendingNetworkRelease(id) == pending)
            // Only the original owner can make the due attempt at shutdown.
            clock.advance(by: .seconds(1))
        } else {
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            if scenario == .busy { try #require(await daemon.enter(.project("demo"))) }
            clock.advance(by: .seconds(30))
            if scenario == .busy {
                try await waitFor("deferred review") {
                    await daemon.waitingReviews.contains(.container(self.fixture.owner, id))
                }
                try #require(try app.pendingNetworkRelease(id) == pending)
                await daemon.leave(.project("demo"))
            }
            try await clock.waitForAlarm(in: .seconds(1))
            try #require(try app.pendingNetworkRelease(id) == pending)
            clock.advance(by: .seconds(1))
            try await waitFor("released by original owner") { try app.pendingNetworkRelease(id) == nil }
            try #require(try await net.perform(.inspect).leases[fixture.owner] == nil)
            try #require(await runtime.launchRequests == 1)
        }
        try await daemon.shutdown()
        try #require(clock.pending == 0)
    }
}


extension RetirementJournalTests {
    fileprivate func reviewRetirement(_ scenario: ScheduleCase) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = RecoveryContractTests()
        let clock = ManualClock()
        let catalog = try await fixture.makeCatalog(in: home)
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let receipt = try await retire(files, using: FakeRuntime())
        let journal = RetirementJournal(home: home)
        let folder = files.root.appendingPathComponent(".deleting-\(receipt.id)")

        if scenario == .exhausted {
            for delay in [0, 3, 10] {
                clock.advance(by: .seconds(delay))
                _ = try #require(try journal.claim(receipt, automatic: true, clock: clock))
            }
            try #require(try journal.pending().first?.attempts.exhausted == true)
            try #require(await !daemon.discoverWork(.durable).contains(.retirement(receipt.resourceKey)))
            _ = await daemon.review(.retirement(receipt.resourceKey))
            try #require(clock.pending == 0)
            try #require(try StorageIdentity(in: folder) == receipt.storage)
        } else {
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(300))
            try await clock.waitForAlarm(in: .seconds(1))
            clock.advance(by: .seconds(1))
            try await LifecycleRegressionTests().waitFor("retired disk") { try journal.pending().isEmpty }
            try #require(try !ContainerFiles.isDirectory(folder))
        }
        try await daemon.shutdown()
        try #require(clock.pending == 0)
    }
}


extension LifecycleRegressionTests {
    fileprivate func reviewCommittedDecision(_ scenario: ScheduleCase) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await fixture.setup(runtime, clock: clock)
        await network.interrupt(.commit)
        let result = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(result.code == 2)
        let transaction = try #require(try app.pendingOperation()?.change.id)
        try #require(await daemon.confirmations[transaction] != nil)
        try await clock.waitForAlarm(in: .seconds(1))
        await daemon.dropConfirmation(transaction)
        try await waitFor("lost project notice") { clock.pending == 0 }
        await network.interrupt(nil)

        if scenario == .changedProject {
            _ = await daemon.review(.project("demo", ProjectID()))
            try #require(await daemon.confirmations[transaction] == nil)
            try #require(try app.pendingOperation()?.change.id == transaction)
        } else {
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(300))
            try await clock.waitForAlarm(in: .seconds(1))
            let task = try #require(await daemon.confirmations[transaction])
            let project = try #require(try app.projectIdentity())
            _ = await daemon.review(.project("demo", project))
            try #require(await daemon.confirmations[transaction] == task)
            clock.advance(by: .seconds(1))
            try await daemon.waitForConfirmations([transaction])
            try #require(try app.pendingOperation() == nil)
            try #require(await runtime.launchRequests == 1)
        }
        try await daemon.shutdown()
    }

    fileprivate func reviewHostWait() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let first = try await fixture.setup(FakeRuntime(networkService: network))
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: first)
        try await first.shutdown()

        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: network)
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await network.denyReservations(true)
        try await next.restore(StartupCleanup.run(in: home))
        let original = try #require(await next.hostWork.deadline)
        try await clock.waitForAlarm(in: .seconds(90))
        let before = await network.allocations
        await next.startReconciliation()
        try await clock.waitForAlarm(in: .seconds(30))

        await network.denyReservations(false)
        clock.advance(by: .seconds(30))
        _ = await next.review(.home)
        try #require(await next.hostWork.deadline == original)
        try #require(await network.allocations == before)
        try #require(await runtime.launchRequests == 0)

        clock.advance(by: .seconds(60))
        try await next.waitForHostIdle()
        try #require(await runtime.launchRequests == 1)
        try #require(await network.allocations == before + 1)
        try await next.shutdown()
    }
}

extension RetiredDiskKey {
    static func sample() -> Self {
        Self(
            owner: Owner(project: "demo", service: "app"),
            project: ProjectID(),
            id: ContainerID(),
            operation: TransactionID()
        )
    }
}
