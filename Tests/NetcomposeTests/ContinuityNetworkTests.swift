import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Synchronization
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// The failed deliveries never reach the peer. On recovery, record the
/// receipt before the daemon can acknowledge it and erase it at the peer.
private actor DeletionPeer: NetworkService {
    private var manager = FakeRuntime().networks
    private var disconnected = false
    private var failing = false
    private var delivery: (@Sendable () -> Void)?
    private(set) var sends = [TransactionID]()
    private(set) var applied = [TransactionID]()

    func interrupt() {
        sends.removeAll()
        applied.removeAll()
        failing = true
    }

    func recover(record: @escaping @Sendable () -> Void) {
        failing = false
        delivery = record
    }

    func replace() {
        manager = FakeRuntime().networks
        disconnected = true
    }

    func reconnect() async throws -> NetworkSnapshot {
        disconnected = false
        delivery?()
        return try await manager.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard !disconnected else { throw Problem("Network instance changed") }
        guard case .commit(let id) = command else { return try await manager.perform(command) }
        sends.append(id)
        guard !failing else { throw Problem("Commit unavailable before application") }
        delivery?()
        let response = try await manager.perform(command)
        if response.receipts[id]?.decision == .commit { applied.append(id) }
        return response
    }
}

private final class ContinuitySegment: NetworkSegment {
    let subnet: String
    init(_ subnet: String) { self.subnet = subnet }
}

extension LifecycleRegressionTests {
    @Test func automaticOrphanKeepsNewlyDeclaredFixedRange() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/unattachedRange"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        func service(_ name: String) -> Spec {
            Spec(
                image: fixture.image,
                command: ["run"],
                networks: [Attachment(NetworkConfig(name: name, subnet: nil))]
            )
        }
        let first = ProjectSpec(name: "demo", services: ["app": service("x")])
        try await send(.up(first, selected: ["app"], build: false), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let range = "10.78.0.0/24"
        let second = ProjectSpec(
            name: "demo",
            services: ["b": service("y")],
            unattachedNetworks: [NetworkConfig(name: "x", subnet: range)]
        )
        try await send(.up(second, selected: ["b"], build: false), to: daemon)
        let ranges = try NetworkReservationStore(home: home, project: "demo").load()
        try #require(ranges.subnets == ["x": range])
        try #require(try await runtime.networks.perform(.inspect).protectedSubnets["demo"] == [range])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func registeredDecisionSurvivesAnExhaustedShutdown() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/decisionAndShutdown"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = DeletionPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let down = fixture.request(.project(.down, nil, ["app"]))

        await peer.interrupt()
        let first = await daemon.handle(down)
        try #require(first.code == 2)
        let request = try #require(first.operationID)
        let tx = try #require(try app.pendingOperation()?.change.id)
        for seconds in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(seconds))
            clock.advance(by: .seconds(seconds))
        }
        try await daemon.waitForConfirmations([tx])
        try #require(try app.cleanupExhausted(tx))
        let marker = ShutdownHandoff(home: home)
        try marker.record(.network)
        for _ in 0..<3 { try marker.beginAutomaticRecovery() }

        let next = try await fixture.setup(runtime, clock: clock)
        await peer.recover {}
        _ = await next.review(.transaction("demo", tx))
        try #require(await peer.sends == Array(repeating: tx, count: 4))
        try #require(await peer.applied.isEmpty)

        let result = await next.handle(down)
        try #require(result.code == 0 && result.operationID == request, "\(result.stderr)")
        try #require(await peer.sends == Array(repeating: tx, count: 5))
        try #require(await peer.applied == [tx])
        try #require(try LocalStorage(home: home).result(request)?.code == 0)
        try #require(try app.load() == nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true], [false, true])
    func targetedDownResumesTheExhaustedDecisionAfterAcceptance(replaced: Bool, cold: Bool) async throws {
        let rule =
            cold
            ? "decisionAfterRestart/\(replaced)" : replaced ? "decisionAfterReplacement" : "explicitRetry"
        let trial = try Evidence.Trial(["boundary/executed/continuity/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = DeletionPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        var daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        let disk = try #require(try app.load()?.id)
        let down = fixture.request(.project(.down, nil, ["app"]))
        let stale = try await peer.perform(.inspect)
        await peer.interrupt()
        let first = await daemon.handle(down)
        try #require(first.code == 2)
        let request = try #require(first.operationID)
        let pending = try #require(try app.pendingOperation())
        let tx = pending.change.id
        try #require(pending.committed)
        try #require(await peer.sends == [tx])

        for seconds in [1, 3, 10] {
            try await clock.waitForAlarm(in: .seconds(seconds))
            clock.advance(by: .seconds(seconds))
        }
        try await daemon.waitForConfirmations([tx])
        let budget = try #require(try app.pendingOperation()?.decisionAttempts)
        try #require(budget.exhausted && budget.started == 3)
        let attempts = Array(repeating: tx, count: 4)
        try #require(await peer.sends == attempts)

        if cold {
            daemon = try await fixture.setup(runtime, clock: clock)
            try #require(await daemon.isolated["demo"] != nil)
        }
        // Put the peer's first delivery marker on the very same FIFO as
        // registration. Independent observer tasks could invert these events.
        let events = AsyncStream<UUID>.makeStream()
        let marker = UUID()
        await peer.recover { events.continuation.yield(marker) }
        for target in await daemon.discoverWork(.durable) { _ = await daemon.review(target) }
        _ = await daemon.review(.transaction("demo", tx))
        let rejected = await daemon.handle(fixture.request(.project(.up, ["other": fixture.offline], [])))
        try #require(rejected.code == 1 && rejected.operationID == nil)
        try #require(await peer.sends == attempts)
        try #require(await peer.applied.isEmpty)
        try #require(try await peer.perform(.inspect).transactions[tx] == "demo")
        let stillPending = try #require(try app.pendingOperation())
        try #require(stillPending.change.id == tx && stillPending.decisionAttempts == budget)
        let store = LocalStorage(home: home)
        try #require(try store.pendingRequest(request)?.targets == ["app": disk])
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains(tx.description) && report.stdout.contains("retries exhausted"))

        if replaced { await peer.replace() }
        if !replaced {
            let driver = try app.networkReview(using: peer)
            let proposal = RecoveryPlanner.ProjectDecision.commit(tx, removing: [:], stopping: [:])
            var earlier = stale
            if cold {
                let changed = try await #require(throws: Problem.self) {
                    _ = try await driver.resolve(proposal, observed: stale, protecting: [])
                }
                try #require(changed.description == "Network session changed")
                // Isolate the stale inventory check from the prior epoch check.
                earlier.session = try await peer.perform(.inspect).session
            }
            try await #require(throws: UnknownDecision.self) {
                _ = try await driver.resolve(proposal, observed: earlier, protecting: [])
            }
            try #require(await peer.sends == attempts)
            try #require(try app.pendingOperation()?.change.id == tx)
        }
        let retry = await daemon.handle(down, registrations: events.continuation)
        events.continuation.finish()
        var order = [UUID]()
        for await event in events.stream { order.append(event) }
        try #require(retry.code == 0 && retry.operationID == request, "\(retry.stderr)")
        try #require(order == [request, marker])
        try #require(await peer.sends == (replaced ? attempts : attempts + [tx]))
        try #require(await peer.applied == (replaced ? [] : [tx]))
        let after = try await peer.perform(.inspect)
        try #require(after.transactions[tx] == nil && after.leases[fixture.owner] == nil)
        try #require(try app.pendingOperation() == nil)
        try #require(try app.load() == nil)
        try #require(try store.pendingRequest(request) == nil)
        let result = try #require(try store.result(request))
        try #require(result.code == 0 && result.outcomes == ["app": .achieved])
        try #require(await daemon.isolated["demo"] == nil)
        let health = try await send(.health, to: daemon)
        try #require(health.stdout.contains("isolated projects 0"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func selectedUpKeepsOnlyRangesWithSurvivingOwners(changed: Bool) async throws {
        let rule = changed ? "changedUnselected" : "retainedSubnets"
        let trial = try Evidence.Trial(["boundary/executed/continuity/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let fixed = "192.168.77.0/24"
        let fallback = "192.168.78.0/24"
        let proposed = Mutex<[String]>([])
        let manager = NetworkManager { config in
            if let subnet = config.subnet { return ContinuitySegment(subnet) }
            return proposed.withLock { ranges in
                let subnet = ranges.count == 1 ? fallback : fixed
                ranges.append(subnet)
                return ContinuitySegment(subnet)
            }
        }
        let daemon = try await fixture.setup(FakeRuntime(networkService: manager))
        func member(_ name: String, subnet: String? = nil) -> Spec {
            Spec(
                image: fixture.image,
                command: ["run"],
                networks: [
                    Attachment(
                        NetworkConfig(name: name, subnet: subnet)
                    )
                ]
            )
        }
        func up(_ specs: [String: Spec], selecting name: String) async throws {
            let spec = ProjectSpec(name: "demo", services: specs)
            try await send(.up(spec, selected: [name], build: false), to: daemon)
        }
        try await up(["app": member("fixed", subnet: fixed), "unused": fixture.connected], selecting: "app")
        let disk = try #require(try app.load()?.id)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let stopped = try await manager.perform(.inspect)
        try #require(stopped.leases[fixture.owner] == nil)
        try #require(stopped.protectedSubnets["demo"] == [fixed, "10.72.0.0/24"])

        var declaration = ["auto": member("auto")]
        if changed { declaration["app"] = fixture.offline }
        try await up(declaration, selecting: "auto")
        let active = try await manager.perform(.inspect)
        try #require(active.protectedSubnets["demo"] == [fixed])
        try #require(try NetworkReservationStore(app).load().subnets == ["fixed": fixed])
        let automatic = Owner(project: "demo", service: "auto")
        try #require(active.leases[automatic]?.links.first?.ip.hasPrefix("192.168.78.") == true)
        try #require(proposed.withLock { $0 } == [fixed, fallback])
        try await send(.project(.start, nil, ["app"]), to: daemon)
        try #require(try app.load()?.id == disk)
        let resumed = try await manager.perform(.inspect)
        try #require(resumed.leases[fixture.owner]?.links.first?.ip.hasPrefix("192.168.77.") == true)
        try #require(resumed.leases[automatic] == active.leases[automatic])

        try await send(.project(.down, nil, ["app"]), to: daemon)
        try await up(["next": member("next")], selecting: "next")
        let reused = try await manager.perform(.inspect)
        try #require(reused.protectedSubnets["demo"]?.contains(fixed) != true)
        let successor = Owner(project: "demo", service: "next")
        try #require(reused.leases[successor]?.links.first?.ip.hasPrefix("192.168.77.") == true)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}

private actor InterruptedReturn: NetworkService {
    private let network = FakeRuntime().networks
    private(set) var advance = 0
    private(set) var release = 0
    private let lost: Bool
    init(lost: Bool) { self.lost = lost }
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .advance:
            advance += 1
            if advance == 1 { throw Problem("lost transfer before") }
        case .release:
            release += 1
            if release < 3 { throw Problem("lost release before") }
            if release == 3 && lost {
                _ = try await network.perform(command)
                throw Problem("lost release after")
            }
        default: break
        }
        return try await network.perform(command)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func policyWaitDoesNotHideTheFinalReturn(lost: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/policyTransfer/\(lost)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = InterruptedReturn(lost: lost)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .always,
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let file = try app
        let id = try #require(try file.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(7)
        try await waitFor("policy exit saved") {
            try file.restartHistory(id).lastExit?.code == 7
        }

        func scan(_ seconds: Int) async {
            clock.advance(by: .seconds(seconds))
            for scope in [InventoryScan.memory, .durable] {
                for key in await daemon.discoverWork(scope) { _ = await daemon.review(key) }
            }
        }

        await scan(1)
        try await waitFor("transfer") { await peer.advance == 1 }
        for (index, seconds) in [1, 3, 10].enumerated() {
            await scan(seconds)
            try await waitFor("return") { await peer.release == index + 1 }
        }
        await scan(60)
        await scan(300)
        try await waitFor("replacement") { await member.state == .running }
        try #require(try file.pendingNetworkRelease(id) == nil)
        try #require(await peer.release == 3)
        try #require(await runtime.launchRequests == 2)
        try #require(try await peer.perform(.inspect).leases[fixture.owner] != nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private actor ExpiringTransfer: NetworkService {
    let manager = FakeRuntime().networks
    let clock: ManualClock
    private(set) var expired = false
    private(set) var transfers = 0
    private var expiresOnInspection: Int?
    private var stop: (ContainerFiles, Int)?
    private(set) var acquisitions = 0

    func interrupt(with file: ContainerFiles, onInspection count: Int) {
        stop = (file, count)
    }

    init(_ clock: ManualClock) { self.clock = clock }

    func expire(onInspection count: Int) {
        expiresOnInspection = count
    }

    private func expire() {
        expired = true
        clock.advance(by: .seconds(60))
    }

    var armed: Bool { expiresOnInspection != nil }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let reply = try await manager.perform(command)
        if case .inspect = command, let (file, count) = stop {
            stop = count == 1 ? nil : (file, count - 1)
            if count == 1 {
                guard let record = try file.load() else { throw Problem("Missing stop target") }
                try file.recordStops([record])
            }
        }
        if case .acquire = command { acquisitions += 1 }
        if case .advance = command {
            transfers += 1
            if !expired { expire() }
        } else if case .inspect = command, let count = expiresOnInspection {
            expiresOnInspection = count > 1 ? count - 1 : nil
            if count == 1 { expire() }
        }
        return reply
    }
}

extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func stopBeforeAllocationReservation(reacquire: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/stopBeforeAllocation/\(reacquire)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = ExpiringTransfer(clock)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let file = try app
        let id = try #require(try file.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await waitFor("eligible exit") { try file.restartHistory(id).unconsumed != nil }
        clock.advance(by: .milliseconds(100))
        let key = ReconciliationTarget.container(fixture.owner, id)
        if reacquire {
            _ = await daemon.review(key)
            try #require(await peer.expired)
        }

        let transfers = await peer.transfers
        let acquisitions = await peer.acquisitions
        await peer.interrupt(with: file, onInspection: reacquire ? 3 : 2)
        _ = await daemon.review(key)
        try #require(try file.load()?.manuallyStopped == true)
        try #require(try file.restartHistory(id).unconsumed == nil)
        try #require(await peer.transfers == transfers)
        try #require(await peer.acquisitions == acquisitions)
        try #require(await runtime.launchRequests == 1)
        await daemon.beginShutdown()
        try trial.finish(.passed)
    }

    @Test func expiredPolicyAdmissionKeepsTheDueExit() async throws {
        try await checkExpiry(again: nil)
    }

    @Test(arguments: [1, 2, 3])
    func retryCanExpireAgainDuringNetworkObservation(inspection: Int) async throws {
        try await checkExpiry(again: inspection)
    }

    @Test func expiredLeaseObservationCannotStartATransfer() async throws {
        try await checkExpiry(again: nil, beforeTransfer: true)
    }

    private func checkExpiry(again inspection: Int?, beforeTransfer: Bool = false) async throws {
        let idSuffix = beforeTransfer ? "/beforeTransfer" : inspection.map { "/inspection/\($0)" } ?? ""
        let trial = try Evidence.Trial(["boundary/executed/continuity/expiredPolicyAdmission" + idSuffix])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock(deliverAlarms: false)
        let peer = ExpiringTransfer(clock)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(1),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)

        let file = try app
        let id = try #require(try file.load()?.id)
        let guest = try #require(await runtime.current)
        await guest.exit(1)
        try await waitFor("eligible exit") { try file.restartHistory(id).unconsumed != nil }
        let key = ReconciliationTarget.container(fixture.owner, id)
        if beforeTransfer { await peer.expire(onInspection: 2) }
        clock.advance(by: .milliseconds(100))
        _ = await daemon.review(key)
        try #require(await peer.expired)
        try #require(await peer.transfers == (beforeTransfer ? 0 : 1))
        try #require(await runtime.launchRequests == 1)
        let pending = try file.restartHistory(id)
        try #require(pending.unconsumed != nil && pending.attempts == 0)

        if let inspection {
            // Session, controller and allocation each inspect the current lease.
            await peer.expire(onInspection: inspection)
            _ = await daemon.review(key)
            try #require(await !peer.armed)
            try #require(await runtime.launchRequests == 1)
            try #require(try file.restartHistory(id) == pending)
        }

        // Delivery now requires a new scope. No clock advance, renewal of
        // the old grant or synthetic wakeup in the runtime is involved.
        _ = await daemon.review(key)
        _ = await daemon.review(key)
        try #require(await runtime.launchRequests == 2)
        try #require(try file.restartHistory(id).attempts == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private final class AdmissionCutClock: LifecycleClock {
    @TaskLocal static var target: Int = 0
    @TaskLocal static var queue = false
    let alarm = ManualClock()
    let timer = ManualClock(deliverAlarms: false)
    let step = Mutex(0)
    var now: ContinuousClock.Instant {
        if Self.target > 0 {
            let position = step.withLock {
                $0 += 1
                return $0
            }
            if position == Self.target { timer.advance(by: .seconds(30)) }
        }
        return timer.now
    }
    var minimumResolution: Duration { timer.minimumResolution }
    var wallNow: Date { timer.wallNow }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        if Self.queue {
            try await alarm.sleep(until: alarm.now + (deadline - timer.now), tolerance: tolerance)
        } else {
            try await timer.sleep(until: deadline, tolerance: tolerance)
        }
    }
}


extension LifecycleRegressionTests {
    @Test func retryExpiryAcrossAdmission() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/admissionWindow"])
        // Registration reads the initial time. Sweep subsequent clock reads
        // through queue entry and both sides of membership validation.
        for position in 2...6 {
            try await LifecycleRegressionTests().expireAtAdmission(.reading(position))
        }
        try trial.finish(.passed)
    }

    @Test(arguments: [true, false])
    func queueExpiryIsIndependentOfWakeupOrder(timerFirst: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/admissionQueue/\(timerFirst)"])
        try await expireAtAdmission(.queued(timerFirst: timerFirst))
        try trial.finish(.passed)
    }

    private enum AdmissionCut {
        case reading(Int)
        case queued(timerFirst: Bool)
    }

    private func expireAtAdmission(_ cut: AdmissionCut) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = AdmissionCutClock()
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let file = try app
        let id = try #require(try file.load()?.id)
        let guest = try #require(await runtime.current)
        let member = try await daemon.workspace("demo").existing("app")
        await guest.exit(1)
        try await waitFor("deadline") { await member.restartDeadline != nil }
        clock.timer.advance(by: .milliseconds(100))
        let ticket = try #require(await member.reviewDeadlines(for: id))
        let before = try file.restartHistory(id)
        switch cut {
        case .reading(let position):
            await AdmissionCutClock.$target.withValue(position) {
                await daemon.deliverRestart(member, token: ticket)
            }
            try #require(clock.step.withLock { $0 } >= position)
        case .queued(let timerFirst):
            let claim = await daemon.workspace("demo").resource(for: ["app"], action: .start)
            try #require(await daemon.enter(claim))
            let work = Task {
                await AdmissionCutClock.$queue.withValue(true) {
                    await daemon.deliverRestart(member, token: ticket)
                }
            }
            try await clock.alarm.waitForAlarm(in: .seconds(30))
            clock.timer.advance(by: .seconds(30))
            if timerFirst {
                clock.alarm.advance(by: .seconds(30))
                await work.value
                await daemon.leave(claim)
            } else {
                await daemon.leave(claim)
                await work.value
            }
        }
        let after = try file.restartHistory(id)
        try #require(after == before)
        try #require(await runtime.launchRequests == 1)
        for _ in 0..<2 { _ = await daemon.review(.container(fixture.owner, id)) }
        try #require(await runtime.launchRequests == 2)
        try #require(try file.restartHistory(id).attempts == 1)
        try await daemon.shutdown()
    }
}
