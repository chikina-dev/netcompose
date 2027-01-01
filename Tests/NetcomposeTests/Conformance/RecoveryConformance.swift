import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor RecoveryPeer: NetworkService {
    nonisolated let manager = FakeRuntime().networks
    private var offline = false
    private var delivery = ModelDelivery.ok

    func disconnect(_ value: Bool) { offline = value }
    func interruptRelease(_ outcome: ModelDelivery) { delivery = outcome }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard !offline else { throw Problem("Offline") }
        guard case .declare(_, let ranges, _) = command, ranges.isEmpty else {
            return try await manager.perform(command)
        }
        let outcome = delivery
        delivery = .ok
        if outcome == .before { throw Problem("Undelivered release") }
        let result = try await manager.perform(command)
        if outcome == .after { throw Problem("Lost release receipt") }
        return result
    }
}


private struct RecoveryFixture {
    let fixture: RecoveryContractTests
    let scope: RecoveryNode.Scope
    let files: ContainerFiles
    let original: ProjectID
    let session: Generation
    let peer = RecoveryPeer()
    let runtime: FakeRuntime
    var daemon: Daemon

    init(_ fixture: RecoveryContractTests, scope: RecoveryNode.Scope) async throws {
        self.fixture = fixture
        self.scope = scope
        files = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let first = try await fixture.setup(FakeRuntime())
        let project = await first.workspace("demo")
        switch scope {
        case .protected:
            _ = try await project.run(
                .up,
                specs: ["app": fixture.offline],
                selected: [],
                source: .compose(unattached: [fixture.lan])
            )
        case .isolated:
            _ = try await project.run(
                .up,
                specs: ["app": fixture.offline, "worker": fixture.connected],
                selected: []
            )
        }
        try await first.shutdown()
        original = try #require(try files.projectIdentity())
        switch scope {
        case .protected:
            let store = NetworkReservationStore(files)
            try store.db.update { try $0.write(store.key, Data("broken".utf8)) }
        case .isolated:
            try Data().write(to: files.directory.appendingPathComponent("config.json"))
            await peer.disconnect(true)
        }

        runtime = FakeRuntime(networkService: peer)
        daemon = Daemon(home: fixture.home, runtime: runtime, catalog: await first.catalog)
        try await daemon.restore(StartupCleanup.run(in: fixture.home))
        session = try await peer.manager.perform(.inspect).session
    }

    func observe() async throws -> RecoveryNode {
        let current = try files.projectIdentity()
        let pending = try files.pendingRelease()
        if let pending { try #require(pending.owner == original) }
        let state = try await peer.manager.perform(.inspect)
        let reserved = await peer.manager.reservedSubnets()
        if scope == .isolated {
            try #require(await daemon.isolated["demo"] != nil)
            try #require(await runtime.guests[fixture.owner] == nil)
        }
        return await RecoveryNode(
            scope: scope,
            member: current == nil ? .free : current == original ? .original : .replacement,
            pending: pending != nil,
            reserved: reserved.contains(try #require(fixture.lan.subnet)),
            rotated: state.session != session,
            launches: runtime.launchRequests
        )
    }

    mutating func perform(_ event: ModelEvent<RecoveryNode>) async throws {
        let project = await daemon.workspace("demo")
        switch event.action {
        case .open: throw ModelViolation.invalid("duplicate recovery")
        case .read: break
        case .release:
            await peer.interruptRelease(event.outcome)
            do {
                if try files.pendingRelease() != nil {
                    try await project.releaseSubnets()
                } else {
                    _ = try await project.run(.down, selected: [])
                }
                try #require(event.outcome == .ok)
            } catch let pending as RecoveryPending {
                try #require(event.outcome != .ok)
                try #require(try files.pendingRelease()?.id == pending.transaction)
            }

        case .reopen:
            await daemon.beginShutdown()
            // The model's reopen edge includes the due reconciliation.
            let clock = ManualClock(wallNow: await daemon.clock.wallNow.addingTimeInterval(1))
            daemon = Daemon(home: fixture.home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
            try await daemon.restore(StartupCleanup.run(in: fixture.home))

        case .replace:
            _ = try await project.run(
                .up,
                specs: ["app": fixture.offline],
                selected: [],
                source: .compose(unattached: [fixture.lan])
            )
        case .late, .stale:
            let expected = event.action == .late ? session : try await peer.manager.perform(.inspect).session
            let clear = NetworkCommand.declare("demo", [], retiring: original)
            await #expect(throws: Problem.self) { try await peer.manager.receive(clear, session: expected) }

        case .start:
            await peer.disconnect(event.outcome == .before)
            let result = await daemon.handle(fixture.request(.project(.start, nil, ["worker"])))
            try #require((result.code == 0) == (event.outcome == .ok), "\(result.stderr)")
        case .reject:
            let result = await daemon.handle(fixture.request(.project(.start, nil, ["app"])))
            try #require(result.code != 0)
        }
    }
}


extension ModelConformance {
    @Test func recovery() async throws {
        let graph = try ModelGraph<RecoveryNode>.load(from: directory)
        typealias Event = ModelEvent<RecoveryNode>
        var observations = 0

        func run(_ scope: RecoveryNode.Scope, _ inputs: [Event]) async throws {
            let fixture = RecoveryContractTests()
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            var sut = try await RecoveryFixture(fixture, scope: scope)
            var prefix = [String]()
            do {
                var candidates = try await graph.start(scope.rawValue, observed: sut.observe())
                for event in inputs {
                    prefix.append(event.label)
                    try await sut.perform(event)
                    let observed = try await sut.observe()
                    guard let next = try? graph.step(candidates, event, matching: { $0 == observed }) else {
                        throw ModelViolation.invalid("unexpected observation \(observed)")
                    }
                    candidates = next
                    observations += 1
                }
            } catch {
                try? await sut.daemon.shutdown()
                throw ModelViolation.invalid(
                    "Recovery \(scope) \(prefix.joined(separator: " -> ")): \(error)"
                )
            }
            await sut.peer.disconnect(false)
            try await sut.daemon.shutdown()
        }

        for edge in graph.edges {
            let trial = try Evidence.Trial(edge.requirements())
            try await run(edge.source.scope, graph.path(to: edge).map(\.input))
            try trial.finish(.passed)
        }
        var traces = 0
        for first in [ModelDelivery.before, .after] {
            for retry in [ModelDelivery.before, .after, .ok] {
                let route = "Recovery/\(first.rawValue)/\(retry.rawValue)"
                let trial = try Evidence.Trial([IndependentHistory.rule(route)])
                try await run(
                    .protected,
                    [
                        Event(.reject), Event(.release, first), Event(.release, retry),
                        Event(.reopen), Event(.replace), Event(.late), Event(.stale),
                    ]
                )
                try trial.finish(.passed)
                traces += 1
            }
        }
        let isolated = try Evidence.Trial([IndependentHistory.rule("Recovery/isolated")])
        try await run(.isolated, [Event(.start, .before), Event(.start), Event(.reject), Event(.read)])
        try isolated.finish(.passed)
        traces += 1
        print(
            "Recovery: \(graph.edges.count) paths, \(traces) independent traces, \(observations) observations"
        )
    }
}
