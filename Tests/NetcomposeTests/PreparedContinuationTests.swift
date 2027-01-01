import Darwin
import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private struct ExitAfterPrepare: NetworkService {
    let network: any NetworkService
    let marker: URL

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let reply = try await network.perform(command)
        if case .prepare(let change) = command {
            try terminateWriter(at: change.id.description, witness: marker)
        }
        return reply
    }
}

private actor PreparedPeer: NetworkService {
    let network: SurvivingNetwork
    private var delivery: (@Sendable () -> Void)?
    private(set) var aborts = [TransactionID]()
    private(set) var applied = [TransactionID]()
    private(set) var prepares = [TransactionID]()

    init(_ network: SurvivingNetwork) { self.network = network }

    func recover(onSend: @escaping @Sendable () -> Void) { delivery = onSend }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .prepare(let change) = command { prepares.append(change.id) }
        guard case .abort(let id) = command else { return try await network.perform(command) }
        aborts.append(id)
        guard let delivery else { throw Problem("Abort unavailable") }
        delivery()
        let reply = try await network.perform(command)
        // A subsequent acknowledgement may retire the peer's receipt.
        let snapshot = try await network.perform(.inspect)
        if snapshot.receipts[id]?.decision == .abort { applied.append(id) }
        return reply
    }
}

@Suite(.timeLimit(.minutes(1)))
struct PreparedContinuationTests {
    @Test func exhaustedAbortNeedsAcceptedUp() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuation/preparedAbort"])
        let fixture = RecoveryContractTests()
        let home = fixture.home
        let network = SurvivingNetwork()
        let endpoint = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
        let listener = try network.serve(at: endpoint)
        defer {
            listener.close()
            try? FileManager.default.removeItem(at: endpoint)
            try? FileManager.default.removeItem(at: home)
        }

        let project = ProjectSpec(name: "demo", services: ["app": fixture.connected])
        let command = fixture.request(.up(project, selected: ["app"], build: false))
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [home = home as URL, endpoint = endpoint as URL, command = command as Request] in
            let peer = ExitAfterPrepare(
                network: SurvivingNetwork.connection(to: endpoint),
                marker: home.appendingPathComponent("prepared")
            )
            let catalog = try await RecoveryContractTests().makeCatalog(in: home)
            let daemon = Daemon(home: home, runtime: FakeRuntime(networkService: peer), catalog: catalog)
            try await daemon.restore(StartupCleanup.run(in: home))
            _ = await daemon.handle(command)
            throw Problem("Prepare did not reach networkd")
        }

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let operation = try #require(try files.pendingOperation())
        let id = try #require(operation.requestID)
        let tx = operation.change.id
        let marker = try String(contentsOf: home.appendingPathComponent("prepared"), encoding: .utf8)
        try #require(marker == tx.description)
        try #require(try files.candidate(tx).decision == .open)
        try #require(operation.decisionAttempts == nil)
        let prepared = try await network.beginRecovery()
        try #require(prepared.transactions == [tx: "demo"])
        try #require(prepared.leases[fixture.owner] != nil && prepared.bindings.isEmpty)

        let peer = PreparedPeer(network)
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let target = ReconciliationTarget.transaction("demo", tx)
        for _ in 0..<5 {
            clock.advance(by: .seconds(30))
            _ = await daemon.review(target)
        }
        let sends = await peer.aborts
        try #require(try files.cleanupExhausted(tx))
        #expect(sends == Array(repeating: tx, count: 4))
        try #require(await runtime.launchRequests == 0)

        let events = AsyncStream<UUID>.makeStream()
        let delivery = UUID()
        await peer.recover { events.continuation.yield(delivery) }
        clock.advance(by: .seconds(30))
        let work = await daemon.discoverWork(.durable)
        try #require(work.contains(target))
        _ = await daemon.review(target)
        let different = ProjectSpec(name: "demo", services: ["other": fixture.connected])
        for other in [
            fixture.request(.up(different, selected: ["other"], build: false)),
            fixture.request(.project(.start, nil, ["app"])),
        ] {
            let unrelated = await daemon.handle(other)
            try #require(unrelated.operationID != id)
            try #require(await peer.aborts == sends)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await daemon.handle(command, registrations: events.continuation)
        }
        let rejected = await cancelled.value
        try #require(rejected.code != 0 && rejected.operationID == nil)
        try #require(await peer.aborts == sends)
        try #require(try files.cleanupExhausted(tx))
        let waiting = try await network.perform(.inspect)
        try #require(waiting.transactions == [tx: "demo"] && waiting.receipts[tx] == nil)

        let resumed = await daemon.handle(command, registrations: events.continuation)
        events.continuation.finish()
        var order = [UUID]()
        for await event in events.stream { order.append(event) }
        try #require(resumed.operationID == id && resumed.code != 0, "\(resumed.stderr)")
        try #require(order == [id, delivery])
        try #require(await peer.aborts == Array(repeating: tx, count: 5))
        try #require(await peer.applied == [tx])
        try #require(await peer.prepares.isEmpty)
        try #require(await runtime.launchRequests == 0)
        let after = try await network.perform(.inspect)
        try #require(
            after.instance == prepared.instance && after.transactions.isEmpty && after.leases.isEmpty
        )
        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        try #require(try reopened.pendingAbort() == nil)
        try #require(try reopened.pendingOperations().isEmpty)
        try #require(try reopened.inspect().record == nil)
        let result = try #require(try LocalStorage(home: home).result(id))
        try #require(result.outcomes == ["app": .failed] && result.code == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
