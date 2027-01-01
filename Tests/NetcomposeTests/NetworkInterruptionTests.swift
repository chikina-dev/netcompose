import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import TestModel
import Testing

@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

private actor FaultChannel: NetworkService {
    typealias Point = NetworkInterruption.Point
    nonisolated let manager = FakeRuntime().networks
    private var pending: ArraySlice<NetworkInterruption.Cut> = []
    private(set) var delivered = [NetworkInterruption.Cut]()
    private(set) var applied = [Point]()
    private var disconnected = false
    private(set) var clearRequests = 0

    func arm(_ input: NetworkInterruption) {
        pending = input.cuts[...]
        disconnected = input.first.point == .reconnect
    }

    private func check(_ point: Point, _ timing: RecoveryScenario.Timing) throws {
        if timing == .after { applied.append(point) }
        guard let next = pending.first, next.point == point, next.timing == timing else { return }
        delivered.append(pending.removeFirst())
        throw Problem("Interrupted \(point) \(timing)")
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        // Clearing can lose both the mutation reply and the follow-up read.
        if applied.contains(.clearExclusion), pending.first?.point == .clearExclusion {
            try check(.clearExclusion, .before)
            let reply = try await manager.perform(.inspect)
            if let cut = pending.first, cut.timing == .after {
                delivered.append(pending.removeFirst())
                throw Problem("Lost exclusion observation")
            }
            return reply
        }
        return try await perform(.inspect)
    }

    func reconnect() async throws -> NetworkSnapshot {
        try check(.reconnect, .before)
        let state = try await manager.perform(.inspect)
        disconnected = false
        try check(.reconnect, .after)
        return state
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard !disconnected else { throw Problem("Connection invalidated") }
        let point: Point
        switch command {
        case .exclude(_, let ranges): point = ranges == nil ? .clearExclusion : .exclude
        case .handoff: point = .reset
        case .retireRequests: point = .retire
        case .inspect: point = .inspect
        case .detach: point = delivered.isEmpty ? .builderDetach : .detach
        case .release: point = delivered.isEmpty ? .builderRelease : .release
        case .prepare, .attach, .activate, .commit, .abort, .restore, .declare, .acknowledge, .define,
            .acquire, .advance, .cancelPrepare, .claimAbort, .builder:
            return try await manager.perform(command)
        }
        if point == .clearExclusion { clearRequests += 1 }
        try check(point, .before)
        let state = try await manager.perform(command)
        try check(point, .after)
        return state
    }
}

extension RecoveryContractTests {
    @Test(arguments: NetworkInterruption.required)
    func controlPlaneFailures(_ input: NetworkInterruption) async throws {
        try await RecordedScenario.interruption(input).verify()
    }

    func runInterruption(_ input: NetworkInterruption, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let channel = FaultChannel()
        let runtime = FakeRuntime(networkService: channel)
        let initial = try await setup(runtime)
        let guest = TrackedBuilder(channel)
        let builder = BuilderVM(networks: channel) { guest }
        let clock = ManualClock()
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: await initial.catalog,
            builder: builder,
            clock: clock
        )
        let reconciliation = Daemon.Reconciliation.networkChanged
        switch input.first.point {
        case .exclude, .clearExclusion, .retire: break
        default: try await daemon.restore(StartupCleanup.run(in: home))
        }
        let prior = try await channel.manager.perform(.inspect).session
        await channel.arm(input)

        trace.mark("primary")
        switch input.first.point {
        case .exclude, .clearExclusion:
            let result = try? await daemon.keepingAvailable(["10.70.0.0/24"]) { true }
            trace.check("ran", expected: input.first.point == .clearExclusion, actual: result == true)
            let pending = await daemon.exclusions
            for id in pending.keys {
                clock.advance(by: .seconds(1))
                _ = await daemon.reviewExclusion(id)
            }
            try await daemon.restore(StartupCleanup.run(in: home))
        case .retire:
            try await #require(throws: Problem.self) { try await channel.perform(.retireRequests) }
            let now = try await channel.manager.perform(.inspect)
            trace.check("retired", expected: input.first.timing == .after, actual: prior != now.session)
            try await daemon.restore(StartupCleanup.run(in: home))
        case .reconnect:
            let result = await daemon.reconcile(reconciliation)
            trace.check("reconnect interrupted", expected: true, actual: result.code != 0)
            if input.second != nil { _ = await daemon.reconcile(reconciliation) }
        case .builderDetach, .builderRelease:
            try await #require(throws: CancellationError.self) {
                try await builder.withConnection { _ in
                    await guest.crash()
                    try await Task.sleep(for: .seconds(10))
                }
            }
            try await #require(throws: Problem.self) { try await builder.shutdown() }
            trace.check("retired", expected: false, actual: await builder.ownsNetwork)
            if input.second != nil { _ = await daemon.reconcile(reconciliation) }
        case .inspect, .detach, .release, .reset:
            throw Problem("Invalid initial network failure")
        }

        trace.mark("injection")
        trace.check("fault count", expected: input.cuts.count, actual: await channel.delivered.count)
        trace.check("injected", expected: true, actual: await channel.delivered == input.cuts)
        var settled: [NetworkInterruption.Point]?
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let result = await daemon.reconcile(reconciliation)
            let state = try await channel.manager.perform(.inspect)
            trace.check("exit code", expected: 0, actual: Int(result.code))
            trace.check("leases", expected: 0, actual: state.leases.count)
            trace.check("bindings", expected: 0, actual: state.bindings.count)
            trace.check("transactions", expected: 0, actual: state.transactions.count)
            trace.check("subnets", expected: 0, actual: await channel.manager.reservedSubnets().count)
            let mutations = await channel.applied.filter { $0 != .inspect }
            if let settled { trace.check("idle", expected: true, actual: mutations == settled) }
            settled = mutations
        }
        if input.first.point == .retire {
            try await #require(throws: Problem.self) {
                try await channel.manager.receive(.exclude(UUID(), ["10.70.0.0/24"]), session: prior)
            }
        }
        try await daemon.shutdown()
        try await builder.shutdown()
    }
}


extension RecoveryContractTests {
    @Test func exclusionRetry() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/exclusionRetry"])
        for input in NetworkInterruption.required
        where input.first.point == .clearExclusion && input.second == nil {
            try await RecoveryContractTests().verifyExclusionRetry(input)
        }
        try trial.finish(.passed)
    }

    private func verifyExclusionRetry(_ input: NetworkInterruption) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let channel = FaultChannel()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await makeDaemon(FakeRuntime(networkService: channel), clock: clock)
        await channel.arm(input)
        let value = try await daemon.keepingAvailable(["10.70.0.0/24"]) { 37 }
        try #require(value == 37)
        let pending = try #require(await daemon.exclusions.values.first)
        clock.advance(by: .milliseconds(999))
        try #require(await daemon.reviewExclusion(pending.id) == pending.due)
        try #require(await channel.clearRequests == 1)
        clock.advance(by: .milliseconds(1))
        try #require(await daemon.reviewExclusion(pending.id) == nil)
        try #require(await daemon.reviewExclusion(pending.id) == nil)
        try #require(await channel.clearRequests == (input.first.timing == .before ? 2 : 1))
        try #require(await daemon.exclusions.isEmpty)
        try #require(try await channel.readOnlySnapshot().exclusions.isEmpty)
        await daemon.beginShutdown()
    }
}
