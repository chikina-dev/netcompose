import Domain
import Foundation
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor CommitChannel: NetworkService {
    let manager = FakeRuntime().networks
    var fault: CommitScenario.Fault?
    private(set) var dropped = 0
    private var inspectRelease: (@Sendable (Owner) async throws -> Void)?
    private(set) var released = [Owner]()

    func observeRelease(_ check: @escaping @Sendable (Owner) async throws -> Void) {
        inspectRelease = check
    }

    init(_ fault: CommitScenario.Fault) { self.fault = fault }
    func reconnectCommit() { fault = nil }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        guard fault == nil else { throw Problem("Decision unavailable") }
        return try await manager.perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .release(let lease) = command {
            released.append(lease.owner)
            try await inspectRelease?(lease.owner)
        }
        if case .commit = command, let fault {
            if fault == .lostReply { try await manager.perform(command) }
            dropped += 1
            throw Problem("Commit unavailable")
        }
        return try await manager.perform(command)
    }
}


extension RecoveryContractTests {
    @Test func restartDuringCommit() async throws {
        var attempts = [CommitTrace]()
        for scenario in CommitScenario.required {
            let trial = try Evidence.Trial(Evidence.commit(scenario))
            let trace = try await RecoveryContractTests().run(scenario)
            try trial.finish(trace.complete ? .passed : trace.firstViolation == nil ? .unchecked : .failed)
            attempts.append(trace)
            if !trace.complete { try ScenarioResult.commit(trace).save("original") }
            #expect(trace.complete, "\(trace.summary)")
        }
        try #require(Coverage(required: CommitScenario.required, attempts: attempts).passed)
    }

    func run(_ scenario: CommitScenario) async throws -> CommitTrace {
        defer { try? FileManager.default.removeItem(at: home) }
        let channel = CommitChannel(scenario.fault)
        let runtime = FakeRuntime(networkService: channel)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let clock = ManualClock()
        let app = try Controller(files: files, runtime: runtime, clock: clock)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        var trace = CommitTrace(scenario)
        var finished = false
        defer {
            if !finished {
                do { try ScenarioResult.commit(trace).save("incomplete") } catch { Issue.record(error) }
            }
        }
        var transaction: TransactionID?
        var original: NetworkBinding?

        for step in scenario.steps {
            switch step {
            case .launch:
                try await #require(throws: RecoveryPending.self) {
                    try await ProjectAdmission(runtime: runtime).submit(
                        .up,
                        specs: ["app": spec],
                        selected: [],
                        members: ["app": app],
                        source: .compose(foreground: scenario.foreground)
                    )
                }
                try #require(await channel.dropped > 0)
                let pending = try #require(try files.pendingOperation())
                transaction = pending.change.id
                try #require(pending.committed)
                let network = try await channel.perform(.inspect)
                let first = try #require(network.bindings[owner])
                original = first
                let prepared = network.transactions[pending.change.id] != nil
                try #require(prepared == (scenario.fault == .undelivered))

            case .exitGuest:
                let guest = try #require(await runtime.current)
                await guest.exit(scenario.exit)
                try await waitForTimer(app, armed: true)
                try await clock.waitForAlarm(in: .milliseconds(100))

            case .deliverDeadline:
                clock.advance(by: .milliseconds(100))
                try await waitForTimer(app, armed: false)
                try await Controller.withMutations([app]) { _ in }

            case .confirm:
                await channel.reconnectCommit()
                let pending = try #require(try files.pendingOperation())
                let confirmation = try await Reconciler.reconcile(
                    project: owner.project,
                    snapshot: channel.perform(.inspect),
                    storage: files,
                    networks: channel,
                    expectedCommit: pending.change.id
                )
                if let targets = pending.foreground {
                    try await StopReconciliation.recoverForeground(
                        #require(confirmation),
                        targets: targets,
                        among: [app]
                    )
                }
                try await Controller.publishRecovered(
                    #require(confirmation),
                    among: [app],
                    networks: channel
                )
                try await app.confirmDecision(
                    transaction: pending.change.id,
                    confirmation: confirmation,
                    removing: nil,
                    foreground: pending.foreground?["app"]
                )
                try files.finish(#require(confirmation).completion)
                // A confirmation only requeues an already-due exit. Wait
                // for normal admission to observe it before sampling the trace.
                if await app.hasPendingDelivery, (await app.restartDeadline ?? clock.now) <= clock.now {
                    try await waitForTimer(app, armed: false)
                }
                try await Controller.withMutations([app]) { _ in }

            case .inspect:
                _ = await app.status
                _ = try await channel.perform(.inspect)

            case .stop:
                try await app.apply(.stop)

            case .repeatDecision:
                let id = try #require(transaction)
                _ = try await channel.perform(.commit(id))

            case .loseReply:
                let id = try #require(transaction)
                let before = await channel.dropped
                try await #require(throws: Problem.self) { try await channel.perform(.commit(id)) }
                try #require(await channel.dropped == before + 1)

            case .staleDetach:
                let retired = try #require(original)
                try await #require(throws: Problem.self) { try await channel.perform(.detach(retired)) }
            }

            let state = try await channel.perform(.inspect)
            let status = await app.status
            trace.observe(
                step,
                launches: await runtime.launchRequests,
                pending: try files.pendingOperation()?.committed == true,
                applied: state.declarations[owner.project] != nil,
                attached: state.bindings[owner] != nil,
                stopped: try files.load()?.manuallyStopped == true,
                retryArmed: await app.hasRestartDeadline,
                published: status.state == .running
            )
        }

        let stopped = scenario.shouldStop(after: scenario.steps)
        try #require(try files.load()?.manuallyStopped == stopped)
        let state = try await channel.perform(.inspect)
        try #require(state.transactions.isEmpty)
        try #require((state.bindings[owner] == nil) == stopped)
        try await app.shutdown()
        finished = true
        return trace
    }

    private func waitForTimer(_ app: Controller, armed: Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while await app.hasPendingDelivery != armed {
            try #require(ContinuousClock.now < end)
            await Task.yield()
        }
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func foregroundStopOwnership(loseReturn: Bool) async throws {
        let rule = loseReturn ? "foregroundReturnBudget" : "foregroundStopOwnership"
        let trial = try Evidence.Trial(["boundary/executed/convergence/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let channel = CommitChannel(.undelivered)
        let runtime = FakeRuntime(networkService: channel)
        let clock = ManualClock(deliverAlarms: false)
        let workspace = Workspace(
            project: "demo",
            home: home,
            runtime: runtime,
            launches: LaunchScope(),
            clock: clock
        )
        try await #require(throws: RecoveryPending.self) {
            try await workspace.run(
                .up,
                specs: ["app": connected, "peer": connected],
                selected: [],
                source: .compose(foreground: true)
            )
        }
        let members = await workspace.targets([])
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let pending = try #require(try files.pendingOperation())
        let targets = try #require(pending.foreground)
        try #require(targets.count == 2)
        await channel.reconnectCommit()
        let receipt = try await Reconciler.reconcile(
            project: "demo",
            snapshot: channel.perform(.inspect),
            storage: files,
            networks: channel,
            expectedCommit: pending.change.id
        )
        let confirmation = try #require(receipt)
        var stale = targets
        stale["app"] = targets["peer"]
        let swapped = stale
        try await #require(throws: Problem.self) {
            try await StopReconciliation.recoverForeground(confirmation, targets: swapped, among: members)
        }
        for member in members { try #require(await member.hasGuest) }
        if loseReturn {
            await channel.observeRelease { _ in throw Problem("Return unavailable") }
            for (delay, count) in [(0, 1), (0, 1), (1, 2), (3, 3), (10, 4), (300, 4)] {
                clock.advance(by: .seconds(delay))
                await #expect(throws: (any Error).self) {
                    try await StopReconciliation.recoverForeground(
                        confirmation,
                        targets: targets,
                        among: members
                    )
                }
                let attempts = await channel.released
                for name in targets.keys {
                    try #require(attempts.filter { $0.service == name }.count == count)
                }
            }
            let id = try #require(targets["app"])
            try #require(try files.pendingNetworkRelease(id)?.attempts == 3)
            try trial.finish(.passed)
            return
        }

        await channel.observeRelease { current in
            for member in members { try #require(await !member.hasGuest) }
            let other = try #require(members.first { $0.owner != current })
            let available = try await Controller.withMutations([other], ifBusy: false) { _ in true }
            try #require(available)
        }
        for _ in 0..<2 {
            try await StopReconciliation.recoverForeground(confirmation, targets: targets, among: members)
        }
        try #require(await channel.released.map(\.service).sorted() == ["app", "peer"])
        try await Controller.publishRecovered(confirmation, among: members, networks: channel)
        for member in members {
            try await member.confirmDecision(
                transaction: pending.change.id,
                confirmation: confirmation,
                removing: nil,
                foreground: targets[member.owner.service]
            )
        }
        try files.finish(confirmation.completion)
        try #require(try files.pendingOperation() == nil)
        try #require(try await channel.perform(.inspect).leases.isEmpty)
        try trial.finish(.passed)
    }
}


extension StopReconciliation {
    fileprivate static func recoverForeground(
        _ confirmation: ConfirmedCommit,
        targets: [String: ContainerID],
        among members: [Controller]
    ) async throws {
        let group = try await admitForeground(confirmation, targets: targets, among: members)
        _ = try await group.converge()
    }
}
