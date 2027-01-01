import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// Decode only the release evidence. A vacant down has no member receipt.
private enum ObservedDeclaration: Codable, Equatable {
    case waiting(SubnetRelease)
    case released(SubnetRelease)
}

/// Keep networkd alive while the caller loses the ability to send one
/// particular mutation. An attempted send is distinct from a peer receipt.
private actor ContinuationPeer: NetworkService {
    private let manager = FakeRuntime().networks
    private var interruptRelease = false
    private var interruptCommit = false
    private var interruptAbort = false
    private(set) var aborts = [TransactionID]()
    private var onDelivery: (@Sendable () -> Void)?
    private(set) var releases = [ProjectID]()
    private(set) var released = [ProjectID]()
    private(set) var commits = [TransactionID]()
    private(set) var committed = [TransactionID]()

    func blockRelease() { interruptRelease = true }
    func blockAbort() { interruptAbort = true }
    func blockCommit() { interruptCommit = true }
    func recover(onDelivery: (@Sendable () -> Void)? = nil) {
        self.onDelivery = onDelivery
        interruptRelease = false
        interruptCommit = false
        interruptAbort = false
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .declare("demo", let ranges, let owner?) where ranges.isEmpty:
            releases.append(owner)
            guard !interruptRelease else { throw Problem("Declaration release unavailable") }
            onDelivery?()
            let response = try await manager.perform(command)
            if response.declarations["demo"] == nil && response.protectedSubnets["demo"] == nil {
                released.append(owner)
            }
            return response
        case .abort(let id):
            aborts.append(id)
            guard !interruptAbort else { throw Problem("Abort unavailable") }
            return try await manager.perform(command)
        case .commit(let id):
            commits.append(id)
            guard !interruptCommit else { throw Problem("Commit unavailable") }
            let response = try await manager.perform(command)
            if response.receipts[id]?.decision == .commit { committed.append(id) }
            return response
        default:
            return try await manager.perform(command)
        }
    }
}

extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func launchUsesTheOriginalDiskAfterDriverWait(replaced: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/driverDisk/\(replaced)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        try await send(.project(.up, ["app": fixture.connected], []), to: daemon)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        let disk = try app.directory.appendingPathComponent("rootfs.ext4")
        let original = home.appendingPathComponent("original")
        await runtime.pauseNextLaunch()
        let start = Task { await daemon.handle(fixture.request(.project(.start, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let manager = FileManager.default
        if replaced {
            try manager.moveItem(at: disk, to: original)
            try manager.copyItem(at: original, to: disk)
        }
        await runtime.resumeLaunch()
        let outcome = await start.value
        try #require((outcome.code == 0) == !replaced)
        try #require(await runtime.launches == (replaced ? 1 : 2))
        if replaced {
            try #require(manager.fileExists(atPath: disk.path))
            try manager.moveItem(at: disk, to: home.appendingPathComponent("copy"))
            try manager.moveItem(at: original, to: disk)
        }
        try? await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func aChangedUpCannotClaimOldPublicationSuccess(foreground: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/changedUp/\(foreground)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = ContinuationPeer()
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let definition = ProjectSpec(name: "demo", services: ["app": fixture.connected])
        await peer.blockCommit()
        let first = await daemon.handle(fixture.request(.up(definition, selected: ["app"], build: false)))
        let operation = try #require(first.operationID)
        let tx = try #require(try app.pendingOperation()?.change.id)
        for _ in 0..<5 {
            clock.advance(by: .seconds(30))
            _ = await daemon.review(.transaction("demo", tx))
        }
        try #require(try app.cleanupExhausted(tx))
        await peer.recover()
        let changed = Spec(image: fixture.image, command: ["changed"], networks: fixture.connected.networks)
        let different = ProjectSpec(name: "demo", services: ["app": changed])
        let command: Request.Command =
            foreground
            ? .foregroundUp(definition, selected: ["app"], build: false)
            : .up(different, selected: ["app"], build: true)
        let response = await daemon.handle(fixture.request(command))
        try #require(response.operationID == operation)
        try #require(response.code == 1 && response.stderr.contains("Run up again"))
        try #require(try LocalStorage(home: home).result(operation)?.code == 0)
        try #require(await runtime.launchRequests == 1)
        try #require(await peer.committed == [tx])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func exhaustedUpSettlesOnlyTheEarlierDecision(aborting: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/up/\(aborting)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = ContinuationPeer()
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let command = fixture.request(.project(.up, ["app": fixture.connected], []))
        if aborting {
            await peer.blockAbort()
            await runtime.rejectLaunch(true)
        } else {
            await peer.blockCommit()
        }
        let first = await daemon.handle(command)
        let id = try #require(first.operationID)
        let file = try app
        let tx = try #require(try await peer.perform(.inspect).transactions.keys.first)
        let attempts = await runtime.launchRequests
        for _ in 0..<5 {
            clock.advance(by: .seconds(30))
            _ = await daemon.review(.transaction("demo", tx))
        }
        try #require(try file.cleanupExhausted(tx))
        let sends = aborting ? await peer.aborts : await peer.commits
        try #require(sends == Array(repeating: tx, count: 4))
        await peer.recover()
        await runtime.rejectLaunch(false)
        _ = await daemon.review(.transaction("demo", tx))
        let other = await daemon.handle(fixture.request(.project(.up, ["other": fixture.offline], [])))
        try #require(other.code != 0 && other.operationID == nil)
        try #require(try await peer.perform(.inspect).transactions[tx] == "demo")
        let retried = await daemon.handle(command)
        try #require(retried.operationID == id, "\(retried.code) \(retried.stderr)")
        try #require(try await peer.perform(.inspect).transactions[tx] == nil)
        try #require(await runtime.launchRequests == attempts)
        let final = aborting ? await peer.aborts : await peer.commits
        try #require(final == sends + [tx])
        if aborting {
            try #require(try file.pendingAbort() == nil)
            try #require(retried.code != 0)
        } else {
            try #require(retried.code == 0)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func fullDownResumesTheOriginalDeclarationRelease(vacant: Bool) async throws {
        let trial = try Evidence.Trial([
            vacant
                ? "boundary/executed/continuation/vacantDeclaration"
                : "boundary/executed/continuation/declaration"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = ContinuationPeer()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(FakeRuntime(networkService: peer), clock: clock)
        let project = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline],
            unattachedNetworks: [fixture.lan]
        )
        try await send(.up(project, selected: [], build: false), to: daemon)
        let files = try app
        let owner = try #require(try files.projectIdentity())
        let disk = try #require(try files.load()?.id)
        if vacant { try await send(.project(.down, nil, ["app"]), to: daemon) }

        // There is no NIC to retire via commit. The last fixed range must
        // be released by its original owner even after project deletion.
        await peer.blockRelease()
        let down = fixture.request(.project(.down, nil, []))
        let pending = await daemon.handle(down)
        try #require(pending.code == 2, "\(pending.stderr)")
        let id = try #require(pending.operationID)
        let release = try #require(try files.pendingRelease())
        try #require(release.owner == owner)
        try #require(try files.projectIdentity() == nil)
        try #require(try files.load() == nil)
        let store = LocalStorage(home: home)
        let request = try #require(try store.pendingRequest(id))
        try #require(request.incarnation == owner && request.action == .down)
        try #require(request.targets == (vacant ? [:] : ["app": disk]))
        let declaration = Key<ObservedDeclaration>("request-declarations", id.uuidString)
        if vacant {
            try #require(try files.db.read { try $0.get(declaration) } == .waiting(release))
        }
        let target = ReconciliationTarget.retiredNetwork("demo", release)
        for (attempt, seconds) in [1, 3, 10].enumerated() {
            clock.advance(by: .seconds(seconds) - .milliseconds(1))
            _ = await daemon.review(target)
            try #require(await peer.releases == Array(repeating: owner, count: attempt + 1))
            clock.advance(by: .milliseconds(1))
            _ = await daemon.review(target)
            try #require(await peer.releases == Array(repeating: owner, count: attempt + 2))
        }
        let budget = try #require(try files.db.read { try $0.get(files.cleanupAttempts(.subnets)) })
        try #require(budget.started == 3 && budget.exhausted)
        try #require(try files.cleanupExhausted(release.id))

        // Observe admission and delivery on a single FIFO so concurrent
        // consumers cannot reorder a send before registration.
        let events = AsyncStream<UUID>.makeStream()
        let delivery = UUID()
        await peer.recover { events.continuation.yield(delivery) }
        clock.advance(by: .seconds(60))
        let work = await daemon.discoverWork(.durable)
        try #require(work.contains(target))
        for item in work { _ = await daemon.review(item) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await daemon.handle(down, registrations: events.continuation)
        }
        let rejected = await cancelled.value
        try #require(rejected.code != 0 && rejected.operationID == nil)
        try #require(await peer.releases == Array(repeating: owner, count: 4))
        try #require(await peer.released.isEmpty)
        let remote = try await peer.perform(.inspect)
        try #require(remote.declarations["demo"]?.id == owner)
        try #require(remote.protectedSubnets["demo"] == ["10.72.0.0/24"])
        try #require(try files.pendingRelease() == release)
        try #require(try files.db.read { try $0.get(files.cleanupAttempts(.subnets)) } == budget)
        try #require(try store.pendingRequest(id)?.id == id)
        try #require(try store.result(id)?.code == 2)
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains(release.id.description))
        try #require(report.stdout.contains("retries exhausted"))

        let resumed = await daemon.handle(down, registrations: events.continuation)
        events.continuation.finish()
        var order = [UUID]()
        for await event in events.stream { order.append(event) }
        try #require(resumed.code == 0 && resumed.operationID == id, "\(resumed.stderr)")
        try #require(order == [id, delivery])
        try #require(await peer.releases == Array(repeating: owner, count: 5))
        try #require(await peer.released == [owner])
        let after = try await peer.perform(.inspect)
        try #require(after.declarations["demo"] == nil && after.protectedSubnets["demo"] == nil)
        try #require(try files.pendingRelease() == nil)
        try #require(try store.pendingRequest(id) == nil)
        let result = try #require(try LocalStorage(home: home).result(id))
        try #require(result.code == 0 && result.outcomes == (vacant ? [:] : ["app": .achieved]))
        if vacant {
            try #require(try files.db.read { try $0.get(declaration) } == .released(release))
        } else {
            let receipts = try files.db.read {
                try $0.select(
                    "SELECT service,disk,candidate,kind FROM request_receipts WHERE request=?",
                    [id.uuidString]
                )
            }
            try #require(receipts == [["app", disk.description, release.id.description, "released"]])
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func liveStatusCountsAReadFailureInTheSameReport() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/status"])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock(deliverAlarms: false))
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let config = try app.directory.appendingPathComponent("config.json")
        let preserved = home.appendingPathComponent("saved-config")
        let before = try await send(.health, to: daemon)
        try #require(before.stdout.contains("pending operations 0, isolated projects 0"))
        try manager.moveItem(at: config, to: preserved)
        let report = try await send(.health, to: daemon)
        try #require(report.stdout.contains("demo: Quarantined"))
        try #require(report.stdout.contains("app/config.json"))
        try #require(report.stdout.contains("pending operations 1, isolated projects 1"), "\(report.stdout)")
        try manager.moveItem(at: preserved, to: config)
        let restored = try await send(.health, to: daemon)
        try #require(restored.stdout.contains("pending operations 0, isolated projects 0"))
        try #require(restored.stdout.contains("demo: Healthy"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func aNetworkDecisionCannotBeConfirmedWithAnEmptyChange(local: Bool) async throws {
        let trial = try Evidence.Trial([
            local
                ? "boundary/executed/continuation/localCommit"
                : "boundary/executed/continuation/committedChange"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = ContinuationPeer()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        await peer.blockCommit()
        let result = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(result.code == 2, "\(result.stderr)")
        let request = try #require(result.operationID)
        let files = try app
        let decision = try #require(try files.pendingOperation())
        let id = decision.change.id
        try #require(decision.committed && decision.change.needsNetwork)
        try #require(await peer.commits == [id])
        try #require(try await peer.perform(.inspect).transactions[id] == "demo")
        let gate = try #require(await runtime.gates.last)
        try #require(gate.outcome == .pending)
        let empty = NetworkChange(id: id, project: "demo", requests: [:])
        try #require(!empty.needsNetwork)
        let error = try #require(throws: UnknownDecision.self) {
            if local {
                _ = try Reconciler.localCommit(empty, storage: files)
            } else {
                _ = try CommittedChange(empty, storage: files)
            }
        }
        try #require(error.transaction == id)
        try #require(try files.committedChange(id) == decision.change)
        try #require(!gate.isPublished)
        try #require(await peer.committed.isEmpty)

        await peer.recover()
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations([id])
        try #require(await peer.commits == [id, id])
        try #require(await peer.committed == [id])
        try #require(try await peer.perform(.inspect).transactions[id] == nil)
        try #require(try files.pendingOperation() == nil)
        try #require(await runtime.launchRequests == 1)
        try #require(gate.isPublished)
        let store = LocalStorage(home: home)
        try await waitFor("publication result") { try store.result(request)?.code == 0 }
        try #require(try store.result(request)?.outcomes == ["app": .achieved])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
