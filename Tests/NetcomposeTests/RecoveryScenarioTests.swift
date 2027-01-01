import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Synchronization
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

/// Commands outside the compound-fault model need their own before/after witnesses.
private enum NetworkWitness: CaseIterable {
    case exclude, clearExclusion, retire, acknowledge, define, acquire, cancelPrepare, builder, claimAbort

    func prefix(_ timing: RecoveryScenario.Timing) -> String {
        switch self {
        case .exclude, .clearExclusion, .retire: "interruption/\(self)-\(timing)-none "
        case .acknowledge: "boundary/constructed/ack/\(timing) "
        case .define, .builder: "boundary/executed/registration/\(self)/\(timing) "
        case .acquire: "boundary/executed/acquisition/\(timing)Acquire "
        case .claimAbort: "boundary/executed/claimAbort/\(timing)"
        case .cancelPrepare: "boundary/executed/delayedPrepare/\(timing)Cancellation/"
        }
    }
}

@Test func everyDedicatedCommandHasBothFaultBoundaries() throws {
    let rules = verificationScope()
    for witness in NetworkWitness.allCases {
        for timing in RecoveryScenario.Timing.allCases {
            let prefix = witness.prefix(timing)
            try #require(rules.contains { $0.hasPrefix(prefix) }, "Missing verification rule for \(prefix)")
        }
    }
}


final class RecoveryProbe: NetworkService {
    private struct State {
        var stage = RecoveryTrace.Stage.setup
        var trace: RecoveryTrace
    }

    let manager = FakeRuntime().networks
    private let state: Mutex<State>

    init(_ scenario: RecoveryScenario) {
        state = Mutex(State(trace: RecoveryTrace(scenario)))
    }

    func begin(_ stage: RecoveryTrace.Stage) { state.withLock { $0.stage = stage } }
    var trace: RecoveryTrace { state.withLock { $0.trace } }

    func observe(_ effect: RecoveryScenario.Effect, _ timing: RecoveryScenario.Timing) throws {
        let inject = state.withLock { value in
            value.trace.record(effect, timing, during: value.stage)
        }
        if inject { throw Problem("Injected \(effect) \(timing)") }
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard case .compound(let effect) = Self.coverage(command) else {
            return try await manager.perform(command)
        }
        try observe(effect, .before)
        let result = try await manager.perform(command)
        try observe(effect, .after)
        return result
    }

    private enum Coverage {
        case compound(RecoveryScenario.Effect)
        case dedicated(NetworkWitness)
    }

    private static func coverage(_ command: NetworkCommand) -> Coverage {
        switch command {
        case .inspect: .compound(.inspect)
        case .handoff: .compound(.reset)
        case .prepare: .compound(.prepare)
        case .commit: .compound(.commit)
        case .abort: .compound(.abort)
        case .claimAbort: .dedicated(.claimAbort)
        case .attach: .compound(.attach)
        case .activate: .compound(.activate)
        case .detach: .compound(.detach)
        case .release: .compound(.release)
        case .restore: .compound(.restore)
        case .declare: .compound(.declare)
        case .advance: .compound(.advance)

        case .exclude(_, let ranges): .dedicated(ranges == nil ? .clearExclusion : .exclude)
        case .retireRequests: .dedicated(.retire)
        case .acknowledge: .dedicated(.acknowledge)
        case .define: .dedicated(.define)
        case .acquire: .dedicated(.acquire)
        case .cancelPrepare: .dedicated(.cancelPrepare)
        case .builder: .dedicated(.builder)
        }
    }

    func fail(_ reason: String) { state.withLock { $0.trace.fail(reason) } }
    func checkWrite(_ fault: DatabaseFault?, failure: String) throws {
        guard let fault else { return }
        try fault.remove()
        guard fault.observed(failure) else {
            fail("metadata fault not observed at \(fault.fault.effect)")
            return
        }
        state.withLock { value in
            _ = value.trace.record(fault.fault.effect, fault.fault.timing, during: value.stage)
        }
    }
    func checkFaults() { state.withLock { $0.trace.verifyFaults() } }
    func check(_ result: RecoveryTrace.Observation) { state.withLock { $0.trace.verify(result) } }
}


@Test func pendingTransactionAloneCannotProveAMetadataFault() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let input = try #require(RecoveryScenario.required.first { $0.primary.effect == .finish })
    let injection = try #require(try DatabaseFault(in: home, fault: input.primary))
    let probe = RecoveryProbe(input)
    probe.begin(.primary)
    try probe.checkWrite(injection, failure: RecoveryPending(transaction: TransactionID()).description)
    #expect(probe.trace.violation == "metadata fault not observed at finish")
    #expect(!probe.trace.events.contains { $0.interrupted })
}


/// Observe durable transitions outside the fault injector. In particular,
/// rewriting an already committed candidate is not another decision.
private struct RepairWrites {
    let database: Database
    let previouslyCommitted: Bool

    init(_ files: ContainerFiles) throws {
        database = files.db
        previouslyCommitted = try files.pendingOperation()?.committed == true
        try database.update { rows in
            try rows.execute(
                """
                CREATE TABLE observed_repair(event TEXT NOT NULL);
                CREATE TRIGGER reservation AFTER INSERT ON launch_deliveries
                    BEGIN INSERT INTO observed_repair VALUES(NEW.state); END;
                CREATE TRIGGER delivery AFTER UPDATE OF state ON launch_deliveries
                    WHEN OLD.state != NEW.state
                    BEGIN INSERT INTO observed_repair VALUES(NEW.state); END;
                CREATE TRIGGER decision AFTER INSERT ON records WHEN NEW.namespace='operations'
                    BEGIN INSERT INTO observed_repair
                    VALUES(CASE json_extract(CAST(NEW.value AS TEXT),'$.committed')
                        WHEN 1 THEN 'decide' ELSE 'stage' END); END;
                CREATE TRIGGER completion AFTER DELETE ON records WHEN OLD.namespace='operations'
                    BEGIN INSERT INTO observed_repair VALUES('finish'); END;
                """
            )
        }
    }

    func verify(_ scenario: RecoveryScenario) throws {
        let actual = try database.read { rows in
            try rows.select("SELECT event FROM observed_repair ORDER BY rowid").map { $0[0] }
        }
        var decided = previouslyCommitted
        var observed = [String]()
        for event in actual {
            if event == "stage" { continue }
            if event == "decide" {
                if decided { continue }
                decided = true
            }
            observed.append(event)
        }
        let expected = scenario.faultSites.sites.flatMap { site -> [String] in
            switch site.effect {
            case .dispatch: ["reserved", "started"]
            case .decide, .finish: [site.effect.rawValue]
            default: []
            }
        }
        try #require(observed == expected, "\(scenario.id) observed \(actual)")
    }
}


extension RecoveryContractTests {
    @Test(arguments: RestartPolicy.examples())
    func restartAfterLostReplyFollowsPolicy(_ policy: RestartPolicy) async throws {
        try await RecordedScenario.lostReply(policy).verify()
    }

    func runLostReply(_ policy: RestartPolicy, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = RecoveryProbe(.lostProcessStart)
        let runtime = FakeRuntime(networkService: probe, faults: probe)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: policy, networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        probe.begin(.primary)
        trace.mark("lost reply")
        try await #require(throws: (any Error).self) { try await project.run(.restart, selected: []) }
        probe.begin(.repair)
        try #require(probe.trace.events.contains { $0.interrupted })
        let automatic = policy == .always || policy == .unlessStopped
        let attempts = automatic ? 3 : 2
        trace.check("launch requests", expected: attempts, actual: await runtime.launchRequests)
        for index in 1...2 {
            trace.mark("recover-\(index)")
            let result = await daemon.reconcile(.project("demo"))
            trace.check("exit code", expected: 0, actual: Int(result.code))
            trace.check("launch requests", expected: attempts, actual: await runtime.launchRequests)
            let state = try await project.existing("app").state
            trace.check("running", expected: automatic, actual: state == .running)
            trace.check("stopped", expected: !automatic, actual: state == .stopped)
        }
        if !automatic {
            trace.mark("explicit start")
            _ = try await project.run(.start, selected: ["app"])
            trace.check("launch requests", expected: 3, actual: await runtime.launchRequests)
        }
        try await daemon.shutdown()
    }

    @Test(arguments: RecoveryScenario.repeatedStops)
    func stopRetryBeforeReconciliation(_ scenario: RecoveryScenario) async throws {
        try await checkRecovery(scenario, rule: Evidence.repeatedStop(scenario))
    }

    @Test(arguments: RecoveryScenario.Operation.allCases)
    func compoundFaults(_ operation: RecoveryScenario.Operation) async throws {
        for scenario in RecoveryScenario.required where scenario.operation == operation {
            do { try await RecoveryContractTests().checkRecovery(scenario) } catch {
                Issue.record(error, "Scenario: \(scenario.id)")
            }
        }
    }

    func checkRecovery(_ scenario: RecoveryScenario, rule: String? = nil) async throws {
        let trial = try Evidence.Trial([rule ?? Evidence.recovery(scenario)])
        let trace = try await runRecovery(scenario)
        if let issue = trace.diagnostic {
            try trial.finish(trace.outcome)
            try ScenarioResult.recovery(trace).save("original")
            Issue.record("\(issue)")
        } else {
            try trial.finish(.passed)
        }
    }

    func runRecovery(_ scenario: RecoveryScenario) async throws -> RecoveryTrace {
        defer { try? FileManager.default.removeItem(at: home) }
        let probe = RecoveryProbe(scenario)
        var finished = false
        defer {
            if !finished {
                do { try ScenarioResult.recovery(probe.trace).save("incomplete") } catch {
                    Issue.record(error)
                }
            }
        }
        let runtime = FakeRuntime(networkService: probe, faults: probe)
        // These traces drive recovery explicitly. A wall-clock release retry
        // must not consume the fault reserved for the next recovery pass.
        let clock = ManualClock(deliverAlarms: false)
        var daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let reconciliation = Daemon.Reconciliation.networkChanged

        switch scenario.operation {
        case .up: break
        case .start:
            _ = try await project.run(.up, specs: ["app": connected], selected: [])
            _ = try await project.run(.stop, selected: [])
        case .rollback: await runtime.rejectLaunch(true)
        case .releaseSubnet:
            _ = try await project.run(
                .up,
                specs: ["app": offline],
                selected: [],
                source: .compose(unattached: [lan])
            )
        default:
            _ = try await project.run(.up, specs: ["app": connected], selected: [])
        }

        let original = try await probe.manager.perform(.inspect).bindings[owner]
        var retained: Lease?
        var writes: RepairWrites?
        for step in scenario.steps {
            switch step {
            case .perform:
                probe.begin(.primary)
                let dbFault = try DatabaseFault(
                    in: home,
                    fault: scenario.primary,
                    down: scenario.operation == .down
                )
                let retirementFault = try DatabaseFault(
                    in: home,
                    fault: scenario.interruptsIndependentRetirement ? scenario.secondary : nil,
                    down: true
                )
                var failure = ""
                do {
                    switch scenario.operation {
                    case .up, .rollback:
                        _ = try await project.run(
                            .up,
                            specs: ["app": connected],
                            selected: [],
                            source: .compose(foreground: true)
                        )
                    case .start: _ = try await project.run(.start, selected: [])
                    case .stop: _ = try await project.run(.stop, selected: [])
                    case .restart: _ = try await project.run(.restart, selected: [])
                    case .down, .releaseSubnet: _ = try await project.run(.down, selected: [])
                    case .shutdown: try await daemon.shutdown()
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    failure = String(describing: error)
                }
                try probe.checkWrite(dbFault, failure: failure)
                if let retirementFault {
                    probe.begin(.secondary)
                    try probe.checkWrite(retirementFault, failure: failure)
                }
                if scenario.operation == .restart && scenario.primary.effect == .activateRecord {
                    let record = try #require(try files.load())
                    let binding = try await probe.manager.perform(.inspect).bindings[owner]
                    if case .dispatched(let attempt) = try files.restartIntent(record.id) {
                        if binding?.id != attempt { probe.fail("replacement attempt mismatch") }
                    } else {
                        probe.fail("missing interrupted activation")
                    }
                }
                if scenario.primary.effect == .dispatch {
                    if await runtime.launchRequests != 1 {
                        probe.fail("launch despite failed attempt record")
                    }
                    let saved = try files.load()
                    let intent = try saved.flatMap { try files.restartIntent($0.id) }
                    if intent == nil { probe.fail("unsent restart was discarded") }
                    if case .dispatched = intent { probe.fail("uncommitted attempt marked as dispatched") }
                }
                await runtime.rejectLaunch(false)
                if scenario.operation == .up {
                    let committed = try files.pendingOperation()?.committed == true
                    if committed != scenario.expectsCommit { probe.fail("wrong commit decision") }
                }

            case .interruptRecovery:
                if scenario.interruptsIndependentRetirement { continue }
                clock.advance(by: .seconds(1))
                probe.begin(.secondary)
                if scenario.coldStart {
                    if scenario.operation != .shutdown { try await daemon.shutdown() }
                    daemon = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog, clock: clock)
                    try await daemon.restore(StartupCleanup.run(in: home))
                } else {
                    let dbFault = try DatabaseFault(
                        in: home,
                        fault: scenario.secondary,
                        down: scenario.operation == .down
                    )
                    let result = await daemon.reconcile(.project("demo"))
                    try probe.checkWrite(dbFault, failure: result.stderr)
                    if scenario.secondary?.effect == .dispatch, await runtime.launchRequests != 1 {
                        probe.fail("recovery launched despite failed attempt record")
                    }
                    if scenario.retriesPublicationRead {
                        let calls = probe.trace.events.filter {
                            $0.stage == .secondary && $0.timing == .before
                        }
                        let reads = calls.count { $0.effect == .inspect }
                        let expected = scenario.faultSites[.inspect] + 1
                        let launches = scenario.faultSites[.launch]
                        if result.code != 0 || reads != expected
                            || calls.count(where: { $0.effect == .launch }) != launches
                        {
                            probe.fail("publication read must retry once without repeating launch")
                        }
                    } else if scenario.secondary?.effect == .inspect && result.code == 0 {
                        probe.fail("inspection failed but recovery reported success")
                    }
                }

            case .recover, .verifyAgain:
                probe.checkFaults()
                clock.advance(by: .seconds(step == .recover ? 3 : 10))
                probe.begin(step == .recover ? .repair : .repeatRepair)
                if step == .recover, scenario.secondary == nil, scenario.operation != .shutdown,
                    scenario.steps == [.perform, .recover, .verifyAgain]
                {
                    writes = try RepairWrites(files)
                }
                let response = await daemon.reconcile(reconciliation)
                try writes?.verify(scenario)
                if response.code != 0 { probe.fail("\(step) returned failure: \(response.stderr)") }
                let snapshot = try await probe.manager.perform(.inspect)
                let saved = try files.inspect().record
                if scenario.operation == .up && scenario.expectsCommit && saved?.manuallyStopped != true {
                    probe.fail("missing foreground stop")
                }
                let guest = await runtime.current
                let running = if let guest { await guest.code == nil } else { false }
                let pending = try ContainerFiles.unfinishedProjects(in: home)
                let state: RecoveryScenario.Outcome = running ? .running : (saved == nil ? .absent : .stopped)
                if step == .recover { retained = snapshot.leases[owner] }
                if snapshot.leases[owner] != retained { probe.fail("lease replaced on second recovery") }
                probe.check(
                    RecoveryTrace.Observation(
                        outcome: state,
                        diskPresent: saved != nil,
                        ownsLease: snapshot.leases[owner] != nil,
                        attached: snapshot.bindings[owner].map(snapshot.isActive) ?? false,
                        pending: !pending.isEmpty || !snapshot.transactions.isEmpty,
                        launches: await runtime.launchRequests
                    )
                )
                if !running && snapshot.bindings[owner] != nil { probe.fail("stale attachment") }

            case .repeatStop:
                probe.begin(.retryStop)
                let response = await daemon.handle(request(.project(.stop, nil, [owner.service])))
                if response.code != 0 { probe.fail("idempotent stop refused") }

            case .staleDetach:
                probe.begin(.probe)
                let stale = try #require(original)
                do {
                    _ = try await probe.perform(.detach(stale))
                    probe.fail("retired binding accepted")
                } catch is Problem {}

            case .preview, .status, .inspect:
                probe.begin(.probe)
                switch step {
                case .preview: _ = await daemon.handle(request(.health))
                case .status: _ = await daemon.handle(request(.health))
                default: _ = try await probe.perform(.inspect)
                }
            }
        }

        let trace = probe.trace
        probe.begin(.probe)
        try await daemon.shutdown()
        finished = true
        return trace
    }
}
