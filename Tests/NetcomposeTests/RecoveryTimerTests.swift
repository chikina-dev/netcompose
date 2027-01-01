import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: [1, 2, 3, 4])
    func confirmationTimerStopsAtFirstReceipt(availableAt attempt: Int) async throws {
        try await RecordedScenario.confirmation(attempt).verify()
    }

    func runConfirmation(_ attempt: Int, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime, clock: clock)
        await network.interrupt(.commit)
        let up = request(.project(.up, ["app": connected], []))
        try #require(await daemon.handle(up).code == 2)
        let pending = try #require(try ContainerFiles.pending(in: home)[owner.project])
        try #require(await daemon.confirmations[pending.change.id] != nil)

        await network.interrupt(.offline)
        for (index, seconds) in [1, 3, 10].enumerated() {
            trace.mark("advance-\(seconds)s")
            try await clock.waitForAlarm(in: .seconds(seconds))
            trace.check("failed confirmations", expected: index, actual: await network.offlineCalls)
            if attempt == index + 1 { await network.interrupt(nil) }
            clock.advance(by: .seconds(seconds))
            if attempt == index + 1 { break }
        }
        try await daemon.waitForConfirmations([pending.change.id])
        trace.mark("settled")
        trace.check("pending timers", expected: 0, actual: clock.pending)
        trace.check("confirmed", expected: attempt <= 3, actual: try ContainerFiles.pending(in: home).isEmpty)

        await network.interrupt(nil)
        trace.mark("manual recovery")
        let result = await daemon.reconcile(.project("demo"))
        trace.check("exit code", expected: 0, actual: Int(result.code))
        trace.check("launch requests", expected: 1, actual: await runtime.launchRequests)
        try await daemon.shutdown()
    }

    @Test(arguments: [1, 2, 3])
    func hostRetryStopsAtFirstAllocation(availableAt attempt: Int) async throws {
        try await RecordedScenario.allocation(attempt).verify()
    }

    func runAllocation(_ attempt: Int, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let first = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        _ = try await first.workspace(owner.project).run(.up, specs: ["app": spec], selected: [])
        try await first.shutdown()

        let clock = ManualClock()
        let daemon = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        await network.denyReservations(true)
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(await daemon.hostWork != .idle)

        for (index, seconds) in [90, 180].enumerated() {
            trace.mark("advance-\(seconds)s")
            try await clock.waitForAlarm(in: .seconds(seconds))
            clock.advance(by: .seconds(seconds - 1))
            trace.check("reservations", expected: index + 1, actual: await network.allocations)
            trace.check("launch requests", expected: 1, actual: await runtime.launchRequests)
            if attempt == index + 1 { await network.denyReservations(false) }
            clock.advance(by: .seconds(1))
            if attempt == index + 1 { break }
        }
        try await daemon.waitForHostIdle()
        trace.mark("settled")
        trace.check("pending timers", expected: 0, actual: clock.pending)
        trace.check("reservations", expected: min(3, attempt + 1), actual: await network.allocations)
        trace.check("launch requests", expected: attempt <= 2 ? 2 : 1, actual: await runtime.launchRequests)

        await network.denyReservations(false)
        trace.mark("manual recovery")
        let result = await daemon.handle(request(.project(.start, nil, ["app"])))
        trace.check("exit code", expected: 0, actual: Int(result.code))
        trace.check("launch requests", expected: 2, actual: await runtime.launchRequests)
        try await daemon.shutdown()
    }
}

extension Daemon {
    func waitForConfirmations(_ transactions: Set<TransactionID>) async throws {
        let limit = ContinuousClock.now + .seconds(8)
        while !transactions.isDisjoint(with: confirmations.keys) {
            guard ContinuousClock.now < limit else { throw Problem("Confirmation did not settle") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func dropConfirmation(_ transaction: TransactionID) async {
        guard let entry = confirmations.removeValue(forKey: transaction) else { return }
        await reviews?.replace(entry.target, at: nil)
    }
}
