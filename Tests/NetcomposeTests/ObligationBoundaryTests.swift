import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// The peer records the initial effect before dropping its reply. The
/// controller cannot already have recorded the failure at this boundary.
private actor InterruptedRelease: NetworkService {
    struct Observation {
        let lease: Lease
        let held: Lease?
        let manual: Bool
        let stopped: Bool
        let receiving: Bool
        let reserved: NetworkRelease?
    }

    private let service = FakeRuntime().networks
    private var inspect: (@Sendable (Lease) async throws -> Observation)?
    private var applyBeforeLoss = false
    private(set) var first: Observation?
    private(set) var requests = [Lease]()
    private(set) var applied = [Lease]()

    func interrupt(_ member: Controller, files: ContainerFiles, after: Bool) {
        applyBeforeLoss = after
        inspect = { lease in
            let record = try files.load()
            let manual = record?.manuallyStopped == true
            let pending = try record.flatMap { try files.pendingNetworkRelease($0.id) }
            return await Observation(
                lease: lease,
                held: member.currentLease(),
                manual: manual,
                stopped: !member.hasGuest,
                receiving: member.obligations.contains(.release),
                reserved: pending
            )
        }
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard case .release(let lease) = command else { return try await service.perform(command) }
        requests.append(lease)
        let sample = inspect
        inspect = nil
        if let sample {
            first = try await sample(lease)
            if !applyBeforeLoss { throw Problem("Interrupted before release") }
        }
        let result = try await service.perform(command)
        applied.append(lease)
        if sample != nil { throw Problem("Release reply lost") }
        return result
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: ReleaseHistory.allCases)
    func obligationBoundary(_ scenario: ReleaseHistory) async throws {
        let trial = try Evidence.Trial([scenario.rule])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedRelease()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let sibling = Owner(project: "demo", service: "other")
        var specs = ["app": fixture.connected]
        if !scenario.cold { specs[sibling.service] = fixture.connected }
        try await send(.project(.up, specs, []), to: daemon)

        let files = try app
        let owner = fixture.owner
        let id = try #require(try files.load()?.id)
        let member = try await daemon.workspace("demo").existing("app")
        let before = try await peer.perform(.inspect)
        let lease = try #require(before.leases[owner])
        let siblingVM = await runtime.guests[sibling]
        let target = ReconciliationTarget.container(owner, id)

        enum Holder: Equatable {
            case controller(UUID)
            case journal(ContainerID)
        }
        var tracker = ObligationTracker<UUID, Holder>()
        await peer.interrupt(member, files: files, after: scenario.applied)
        let result = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        try #require(result.code == 2)
        let first = try #require(await peer.first)
        try #require(first.stopped && first.manual && first.lease == lease)
        try tracker.require(lease.id, by: .controller(member.identity))
        try #require(first.held == lease && first.receiving)
        let remote = try await peer.perform(.inspect)
        try #require(remote.leases[owner] == (scenario.applied ? nil : lease))

        let receipt = try #require(try files.pendingNetworkRelease(id))
        try #require(receipt.accepts(lease) && receipt.attempts == 0)
        try #require(first.reserved == receipt)
        try #require(receipt.retryAt == clock.wallNow.addingTimeInterval(1))
        try tracker.transfer(lease.id, from: .controller(member.identity), acceptedBy: .journal(id))
        try await clock.waitForAlarm(in: .seconds(1))
        let report = try await daemon.health()
        let check = try tracker.assessRetry(
            lease.id,
            retained: .journal(id),
            scheduled: await member.nextDeadline == clock.now + .seconds(1),
            reported: report.stdout.contains("demo: Pending")
        )
        try #require(check.owned && check.scheduled && check.reported)

        let responsible: Daemon
        switch scenario {
        case .before, .after:
            responsible = daemon
            clock.advance(by: .seconds(1))
        case .missingWakeBefore, .missingWakeAfter:
            responsible = daemon
            let scheduler = try #require(await daemon.reviews)
            await scheduler.replace(target, at: nil)
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(1))
            try #require(try files.pendingNetworkRelease(id) == receipt)
            try #require(await peer.requests == [lease])
            clock.advance(by: .seconds(29))
        case .coldBefore, .coldAfter:
            await daemon.beginShutdown()
            let launches = await daemon.launches
            try await launches.close().drain().verifyOwner(launches)
            let coldClock = ManualClock(wallNow: clock.wallNow)
            let next = Daemon(
                home: home,
                runtime: runtime,
                catalog: await daemon.catalog,
                clock: coldClock
            )
            try await next.restore(StartupCleanup.run(in: home))
            let replacement = try await next.workspace("demo").existing("app")
            try #require(replacement !== member)
            try #require(await replacement.containerID == id)
            if !scenario.applied {
                try #require(await peer.requests == [lease])
                try await coldClock.waitForAlarm(in: .seconds(1))
                coldClock.advance(by: .seconds(1))
            }
            responsible = next
        case .reuse:
            responsible = daemon
            try await send(.project(.start, nil, ["app"]), to: daemon)
            clock.advance(by: .seconds(1))
        }

        try await waitFor("retire original network record") { try files.pendingNetworkRelease(id) == nil }
        _ = await responsible.review(target)
        let final = try await peer.perform(.inspect)
        if scenario == .reuse {
            let active = try #require(final.bindings[owner])
            try #require(active.lease.id == lease.id && active.lease.registration != lease.registration)
            try #require(final.isActive(active))
            try #require(await peer.applied.isEmpty)
        } else {
            try #require(final.leases[owner] == nil && final.bindings[owner] == nil)
            try #require(await peer.applied == [lease])
        }
        let calls = scenario.applied || scenario == .reuse ? [lease] : [lease, lease]
        try #require(await peer.requests == calls)
        try tracker.resolve(lease.id, by: .journal(id))
        try #require(tracker.outstanding.isEmpty)
        if !scenario.cold {
            let binding = try #require(before.bindings[sibling])
            try #require(final.isActive(binding))
            try #require(await runtime.guests[sibling] === siblingVM)
        }
        try #require(await runtime.launchRequests == specs.count + (scenario == .reuse ? 1 : 0))
        try await responsible.shutdown()
        try trial.finish(.passed)
    }
}
