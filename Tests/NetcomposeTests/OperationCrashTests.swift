import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

func terminateWriter(at point: String, witness: URL) throws -> Never {
    try point.write(to: witness, atomically: true, encoding: .utf8)
    kill(getpid(), SIGKILL)
    while true { pause() }
}


extension RecoveryContractTests {
    @Test(arguments: CrashScenario.required)
    func interruptedDurableOperation(_ scenario: CrashScenario) async throws {
        try await RecordedScenario.crash(scenario).verify()
    }

    func runCrash(_ scenario: CrashScenario, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let previous = try await setup(runtime)
        let stopInProgress = scenario.cut == .stopSaved || scenario.cut == .deletionRequested
        let app = stopInProgress ? Spec(image: image, command: ["run"], restart: .always) : offline
        _ = try await previous.workspace("demo").run(.up, specs: ["app": app], selected: [])
        try await previous.shutdown()

        let location = home
        let files = try ContainerFiles(home: location, project: "demo", service: "app")
        let disk = try files.directory
        let attempt = UUID()
        let cut = scenario.cut
        trace.mark("writer-\(cut)")

        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, cut = cut as CrashScenario.Cut, attempt = attempt as UUID] in
            let store = try ContainerFiles(home: location, project: "demo", service: "app")
            guard let record = try store.load() else { throw Problem("No saved container") }
            let change = NetworkChange(project: "demo", requests: [:])
            switch cut {
            case .stopSaved:
                try store.recordStops([record])

            case .restartRequested, .launchRecorded:
                _ = try store.begin(change, deleting: [:], declaration: nil, restarting: ["app": record.id])
                if cut == .launchRecorded {
                    try store.recordLaunch(record.id, request: change.id, attempt: attempt)
                }

            case .deletionRequested, .deletionDecided, .diskMoved, .diskPurged:
                _ = try store.begin(change, deleting: ["app": record.id], declaration: nil)
                try store.recordStops([record])
                if cut != .deletionRequested {
                    let member = try Controller(files: store, runtime: FakeRuntime())
                    let stopped = try await member.stoppedTarget(for: change.id)
                    try store.decide(
                        change.id,
                        stopped: [stopped],
                        activating: [],
                        leases: [:],
                        declaration: nil
                    )
                }
                if cut == .diskMoved || cut == .diskPurged {
                    let journal = RetirementJournal(home: location)
                    guard let intent = try journal.pending().first, intent.movePending == true else {
                        throw Problem("Missing deletion decision")
                    }
                    guard record.id == intent.id else { throw Problem("Deletion target changed") }
                    let decision = DeletionDecision(intent)
                    let retired = try decision.retire(in: store.root)
                    if cut == .diskPurged {
                        let moved = try journal.move(intent)
                        _ = try retired.purge(matching: moved)
                    }
                }
            }
            try terminateWriter(at: cut.rawValue, witness: location.appendingPathComponent("primary"))
        }
        let marker = location.appendingPathComponent("primary")
        try #require(try String(contentsOf: marker, encoding: .utf8) == cut.rawValue)
        let pending = try files.pendingOperation()
        trace.check("committed", expected: scenario.removesDisk, actual: pending?.committed == true)
        trace.check("operation absent", expected: cut == .stopSaved, actual: pending == nil)

        let interruption = scenario.interruption
        trace.mark("interruption-\(interruption)")
        switch interruption {
        case .beforeFinish, .afterFinish:
            try await #require(processExitsWith: .signal(SIGKILL)) {
                [location = location as URL, interruption = interruption as CrashScenario.Interruption] in
                let store = try ContainerFiles(home: location, project: "demo", service: "app")
                guard let transaction = try store.pendingOperation() else { throw Problem("No decision") }
                if interruption == .afterFinish { try store.simulateCompletion(transaction.change.id) }
                try terminateWriter(
                    at: interruption.rawValue,
                    witness: location.appendingPathComponent("secondary")
                )
            }
            let witness = location.appendingPathComponent("secondary")
            try #require(try String(contentsOf: witness, encoding: .utf8) == interruption.rawValue)
            trace.check(
                "finished",
                expected: interruption == .afterFinish,
                actual: try files.pendingOperation() == nil
            )
        case .resetFailed:
            await network.interrupt(.reset)
        case .none: break
        }

        trace.mark("reopen")
        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        if interruption == .resetFailed {
            trace.check("rejected resets", expected: 1, actual: await network.rejectedResets)
            await network.interrupt(nil)
        }

        let reconciliation = Daemon.Reconciliation.project("demo")
        let restarted = cut == .restartRequested
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let result = await daemon.reconcile(reconciliation)
            trace.check("exit code", expected: 0, actual: Int(result.code))
            trace.check("launches", expected: restarted ? 2 : 1, actual: await runtime.launchRequests)
            trace.check(
                "disk",
                expected: !scenario.removesDisk,
                actual: FileManager.default.fileExists(atPath: disk.path)
            )
            let manual = cut == .stopSaved || cut == .deletionRequested
            let record = try files.load()
            trace.check("record", expected: !scenario.removesDisk, actual: record != nil)
            if let record { trace.check("stop", expected: manual, actual: record.manuallyStopped) }
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
        }
        try await daemon.shutdown()
    }
}


extension RecoveryContractTests {
    enum RestartContinuation: CaseIterable, Sendable {
        case recover, stop, start, down
    }

    @Test(arguments: RestartContinuation.allCases)
    func interruptedRestartKeepsItsOperationID(_ continuation: RestartContinuation) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        try await #require(processExitsWith: .signal(SIGKILL)) { [location = location as URL] in
            let fixture = RecoveryContractTests()
            let runtime = FakeRuntime()
            let catalog = try await fixture.makeCatalog(in: location)
            let daemon = Daemon(home: location, runtime: runtime, catalog: catalog)
            try await daemon.restore(StartupCleanup.run(in: location))
            let app = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
            let up = fixture.request(.project(.up, ["app": app, "db": fixture.offline], []))
            guard await daemon.handle(up).code == 0, let guest = await runtime.guests[fixture.owner] else {
                throw Problem("Missing restart target")
            }
            await guest.observeStop {
                let files = try ContainerFiles(home: location, project: "demo", service: "app")
                guard let id = try files.pendingOperation()?.intent?.operation else {
                    throw Problem("Restart was not admitted")
                }
                try terminateWriter(at: id.uuidString, witness: location.appendingPathComponent("restart-id"))
            }
            _ = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
            throw Problem("Did not stop the original VM")
        }

        let marker = try String(contentsOf: location.appendingPathComponent("restart-id"), encoding: .utf8)
        let id = try #require(UUID(uuidString: marker))
        let store = LocalStorage(home: home)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let tx = try #require(try files.pendingOperation()?.change.id)
        let disk = try #require(try files.load()?.id)
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock())
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.restartIntent(disk) == .requested(tx))
        try #require(try store.result(id)?.outcomes == ["app": .pending])
        try #require(await daemon.observeResult(id).code == 2)
        try #require(await runtime.launchRequests == 0)

        let commands = LifecycleRegressionTests()
        switch continuation {
        case .recover: break
        case .stop: try await commands.send(.project(.stop, nil, ["app"]), to: daemon)
        case .start: try await commands.send(.project(.start, nil, ["app"]), to: daemon)
        case .down: try await commands.send(.project(.down, nil, ["app"]), to: daemon)
        }
        if continuation != .recover {
            try #require(try store.result(id)?.outcomes == ["app": .superseded])
        }
        try await commands.send(.project(.start, nil, ["db"]), to: daemon)
        try await commands.waitFor("restart result") { try !store.unfinishedRequests().contains(id) }
        try await daemon.waitForHostIdle()
        let final = try #require(try store.result(id))
        try #require(final.outcomes == ["app": continuation == .recover ? .achieved : .superseded])
        try #require(final.code == (continuation == .recover ? 0 : 1))
        let launches = await runtime.launchOwners.filter { $0 == owner }
        try #require(launches.count == (continuation == .recover || continuation == .start ? 1 : 0))
        try await daemon.shutdown()
    }


    @Test func withdrawalRetainsTheFailureWhenResultCaptureIsLost() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let db = Database(home: home)
        try db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER lose_response BEFORE UPDATE OF terminal ON requests
                WHEN NEW.terminal=1 BEGIN SELECT RAISE(ABORT,'response lost'); END
                """
            )
        }
        await runtime.rejectLaunch(true)
        let output = await daemon.handle(request(.project(.up, ["app": offline], [])))
        let id = try #require(output.operationID)
        try #require(output.code != 0)
        try #require(await runtime.launchRequests == 1)
        let store = LocalStorage(home: home)
        try #require(try store.result(id) == nil)
        try db.update { rows in
            try rows.execute("DROP TRIGGER lose_response")
            let changed = try rows.change(
                "UPDATE request_members SET outcome='achieved' WHERE request=? AND outcome='failed'",
                [id.uuidString]
            )
            try #require(changed == 1)
        }
        try #require(throws: Problem.self) { try store.capture(id, response: nil) }
        try #require(try store.result(id) == nil)
        try db.update { rows in
            _ = try rows.change(
                "UPDATE request_members SET outcome='failed' WHERE request=?",
                [id.uuidString]
            )
        }
        _ = await daemon.review(.operation(id))
        let result = try #require(try store.result(id))
        try #require(result.outcomes == ["app": .failed])
        try #require(result.code == 1 && result.stderr.contains("Injected start failure"))
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
    }

    @Test(arguments: [false, true], [false, true])
    func inheritedPublicationRequiresEveryGuestOutcome(allExited: Bool, altered: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/publication/inherited/\(allExited)/\(altered)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, allExited = allExited as Bool] in
            let fixture = RecoveryContractTests()
            let peer = InterruptedNetwork()
            let runtime = FakeRuntime(networkService: peer)
            let catalog = try await fixture.makeCatalog(in: location)
            let daemon = Daemon(home: location, runtime: runtime, catalog: catalog, clock: ManualClock())
            try await daemon.restore(StartupCleanup.run(in: location))
            await peer.interrupt(.commit)
            let specs = ["app": fixture.connected, "worker": fixture.offline]
            let response = await daemon.handle(fixture.request(.project(.up, specs, [])))
            guard response.code == 2, let id = response.operationID,
                await runtime.gates.allSatisfy({ !$0.isPublished })
            else { throw Problem("Expected an unpublished group") }
            for service in allExited ? ["worker", "app"] : ["worker"] {
                let owner = Owner(project: "demo", service: service)
                let files = try ContainerFiles(home: location, project: owner.project, service: service)
                guard let vm = await runtime.guests[owner], let disk = try files.load()?.id,
                    let attempt = try files.pendingOperation()?.launchAttempts?[service]
                else { throw Problem("Missing committed guest") }
                await vm.exit(0)
                try await LifecycleRegressionTests().waitFor("saved exit") {
                    try files.restartHistory(disk).lastExit?.generation == attempt
                }
            }
            try terminateWriter(at: id.uuidString, witness: location.appendingPathComponent("pending-up"))
        }
        let marker = try String(contentsOf: location.appendingPathComponent("pending-up"), encoding: .utf8)
        let id = try #require(UUID(uuidString: marker))
        let files = try ContainerFiles(home: location, project: "demo", service: "app")
        let committed = try #require(try files.pendingOperation())
        try #require(committed.committed && committed.launchAttempts?.count == 2)
        if altered {
            try files.db.update { rows in
                try rows.execute("UPDATE operation_participants SET published=1 WHERE service='app'")
            }
        }
        let runtime = FakeRuntime()
        let next = try await setup(runtime)
        let result = try #require(try LocalStorage(home: location).result(id))
        if altered {
            try #require(result.code != 0 && result.outcomes.values.allSatisfy { $0 != .achieved })
            try #require(try files.db.read { try $0.get(files.operation)?.change.id } == committed.change.id)
            try #require(await runtime.launchRequests == 0)
            try await next.shutdown()
            try trial.finish(.passed)
            return
        }
        let expected: OperationResult.Outcome = allExited ? .achieved : .failed
        try #require(result.outcomes == ["worker": expected, "app": expected])
        try #require(result.code == (allExited ? 0 : 1))
        try #require(try files.pendingOperation() == nil)
        try #require(try files.load()?.id == committed.creating?["app"])
        try #require(await runtime.launchRequests == 0)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func acceptedOperationSurvivesLossOfEveryWaiter() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/acceptedWriterDeath"])
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let spec = offline
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, spec = spec as Spec] in
            let runtime = FakeRuntime()
            let catalog = try await RecoveryContractTests().makeCatalog(in: location)
            let daemon = Daemon(home: location, runtime: runtime, catalog: catalog)
            try await daemon.restore()
            await runtime.pauseNextLaunch()
            let receipts = AsyncStream<UUID>.makeStream()
            let command = Request(
                project: "demo",
                service: "",
                command: .project(.up, ["a": spec, "b": spec], [])
            )
            Task {
                _ = await daemon.handle(command, registrations: receipts.continuation)
                receipts.continuation.finish()
            }
            var iterator = receipts.stream.makeAsyncIterator()
            guard let id = await iterator.next() else { throw Problem("Operation was never admitted") }
            try terminateWriter(at: id.uuidString, witness: location.appendingPathComponent("accepted"))
        }

        let value = try String(contentsOf: home.appendingPathComponent("accepted"), encoding: .utf8)
        let id = try #require(UUID(uuidString: value))
        let store = LocalStorage(home: home)
        let files = try ContainerFiles(home: home, project: "demo", service: "a")
        let request = try #require(try store.pendingRequest(id))
        let operation = try #require(try files.pendingOperation())
        try #require(operation.intent?.operation == id)
        try #require(Set(request.targets.keys) == ["a", "b"])
        try #require(operation.creating?.count == 2)
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: ManualClock())
        let result = try #require(try store.result(id))
        try #require(result.outcomes == ["a": .failed, "b": .failed])
        try #require(result.code == 1 && result.stderr.contains("withdrawn"))
        try #require(try !store.unfinishedRequests().contains(id))
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
