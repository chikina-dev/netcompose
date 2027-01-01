import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

actor InFlightNetwork: NetworkService {
    private let underlying = FakeRuntime().networks
    private var scenario: ShutdownScenario?
    private let reached = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var applied = false
    private(set) var dropped = false
    private(set) var calls = 0
    private var failStartup = false

    func denyStartup() { failStartup = true }
    func arm(_ scenario: ShutdownScenario) { self.scenario = scenario }

    func waitUntilHeld() async throws {
        let ready = reached.stream
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in ready {} }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw Problem("Shutdown scenario missed its network call")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func hold() async {
        await withCheckedContinuation {
            pending = $0
            reached.continuation.finish()
        }
    }

    func deliver() {
        pending?.resume()
        pending = nil
    }

    func snapshot() async throws -> NetworkSnapshot { try await underlying.perform(.inspect) }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        calls += 1
        if case .handoff = command, failStartup {
            failStartup = false
            throw Problem("Reset pending")
        }
        guard let scenario, command.boundary == scenario.boundary else {
            return try await underlying.perform(command)
        }
        self.scenario = nil
        if scenario.pause == .before { await hold() }
        // As with XPC, cancellation of the caller cannot retract a delivered request.
        let state = try await Task { try await underlying.perform(command) }.value
        applied = true
        if scenario.pause == .after { await hold() }
        if scenario.loseReply {
            dropped = true
            throw Problem("Response lost during shutdown")
        }
        return state
    }
}


extension NetworkCommand {
    fileprivate var boundary: ShutdownScenario.Boundary? {
        switch self {
        case .prepare: .prepare
        case .attach: .attach
        case .activate: .activate
        case .commit: .commit
        case .abort: .abort
        case .detach: .detach
        case .release: .release
        case .declare: .declare
        case .restore: .restore
        case .handoff: .reset
        case .inspect: .inspect
        case .claimAbort, .retireRequests, .exclude, .acknowledge, .define, .acquire, .advance,
            .cancelPrepare, .builder:
            nil
        }
    }
}


extension RecoveryContractTests {
    @Test(.serialized, arguments: ShutdownScenario.required)
    func shutdownAcrossNetworkCall(_ scenario: ShutdownScenario) async throws {
        try await RecordedScenario.shutdown(scenario).verify()
    }

    func runShutdown(_ scenario: ShutdownScenario, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InFlightNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await makeDaemon(runtime, clock: clock)
        if scenario.boundary != .reset { try await daemon.restore(StartupCleanup.run(in: home)) }
        let project = await daemon.workspace(owner.project)
        let reconciliation = Daemon.Reconciliation.networkChanged

        let command: Request?
        switch scenario.boundary {
        case .prepare, .attach, .activate, .commit, .abort, .release:
            if [.abort, .release].contains(scenario.boundary) { await runtime.rejectLaunch(true) }
            command = request(.project(.up, ["app": connected], []))
        case .detach:
            _ = try await project.run(.up, specs: ["app": connected], selected: [])
            command = request(.project(.stop, nil, []))
        case .declare:
            _ = try await project.run(
                .up,
                specs: ["app": offline],
                selected: [],
                source: .compose(unattached: [lan])
            )
            command = request(.project(.down, nil, []))
        case .restore, .inspect:
            _ = try await project.run(.up, specs: ["app": connected], selected: [])
            command = nil
        case .reset:
            await network.denyStartup()
            try await daemon.restore(StartupCleanup.run(in: home))
            command = nil
        }

        await network.arm(scenario)
        trace.mark("hold-\(scenario.boundary)")
        let work = Task {
            if let command { return await daemon.handle(command) }
            return await daemon.reconcile(.networkChanged)
        }
        try await network.waitUntilHeld()
        trace.check("applied", expected: scenario.pause == .after, actual: await network.applied)
        trace.mark("shutdown")
        await daemon.beginShutdown()
        let closing = Task { try await daemon.shutdown() }
        let attempts = await runtime.launchRequests
        trace.check(
            "admission",
            expected: false,
            actual: await daemon.handle(request(.project(.start, nil, []))).code == 0
        )
        await network.deliver()
        let result = await work.value
        try await closing.value
        if command == nil {
            trace.check("successful recovery", expected: false, actual: result.code == 0)
        }
        trace.check("applied", expected: true, actual: await network.applied)
        trace.check("dropped", expected: scenario.loseReply, actual: await network.dropped)
        trace.check("launches", expected: attempts, actual: await runtime.launchRequests)
        trace.check("timers", expected: 0, actual: clock.pending)

        let finalCalls = await network.calls
        trace.mark("advance-3600s")
        clock.advance(by: .seconds(3600))
        try await daemon.shutdown()
        trace.check("network calls", expected: finalCalls, actual: await network.calls)
        let final = try await network.snapshot()
        trace.check("bindings", expected: 0, actual: final.bindings.count)
        trace.check("names", expected: 0, actual: final.names.count)

        await runtime.rejectLaunch(false)
        let restored = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await restored.restore(StartupCleanup.run(in: home))
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await restored.reconcile(reconciliation)
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
            trace.check("transactions", expected: 0, actual: try await network.snapshot().transactions.count)
            trace.check("launches", expected: attempts, actual: await runtime.launchRequests)
        }
        try await restored.shutdown()
    }
}
