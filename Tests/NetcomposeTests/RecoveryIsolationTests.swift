import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: RecoveryBoundary.required)
    func recoveryBoundary(_ input: RecoveryBoundary) async throws {
        try await RecordedScenario.boundary(input).verify()
    }

    func runBoundary(_ input: RecoveryBoundary, trace: inout RecordedTrace) async throws {
        switch input {
        case .replacement(let event, let timing):
            try await runInterruptedActivation(event, timing: timing, trace: &trace)
        case .concurrent(let first):
            try await runConcurrentWriters(declarationFirst: first == .declaration, trace: &trace)
        case .interrupted(let first, let cut, let cold):
            try await runInterruptedWriters(first, cut: cut, cold: cold, trace: &trace)
        case .removalCrash(let cut):
            try await runRemovalCrash(cut, trace: &trace)
        case .diskBudget:
            try await runDiskBudget(trace: &trace)
        case .sibling(let damage):
            try await runDamagedSibling(damage, trace: &trace)
        case .handoff(let step):
            let phase = try #require(ShutdownHandoff.Phase(rawValue: step.rawValue))
            try await runHandoff(phase, trace: &trace)
        case .receipt(let step, let writable):
            let phase = try #require(ShutdownHandoff.Phase(rawValue: step.rawValue))
            try await runReceipt(phase, writable: writable, trace: &trace)
        }
    }


    private func runReceipt(
        _ phase: ShutdownHandoff.Phase,
        writable: Bool,
        trace: inout RecordedTrace
    ) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let listener = try Listener(home: root)
        let receipt = root.appendingPathComponent("daemon.lock")
        if !writable {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("metadata.db"),
                withIntermediateDirectories: true
            )
        }
        func check(_ step: ShutdownHandoff.Phase) throws {
            if step == phase { throw Problem("Interrupted shutdown") }
        }
        let sequence = ShutdownSequence(home: root, listener: listener)
        trace.mark("shutdown")
        try await #require(throws: (any Error).self) {
            try await sequence.finish(
                guests: { try check(.guests) },
                network: { try check(.network) },
                stopNetwork: { try check(.networkProcess) }
            )
        }
        let marker = try String(contentsOf: receipt, encoding: .utf8)
        trace.check("receipt", expected: true, actual: marker == (writable ? "pending" : ""))
        if writable {
            trace.check("phase", expected: true, actual: try ShutdownHandoff(home: root).pending() == phase)
        }
    }

    private func runHandoff(_ phase: ShutdownHandoff.Phase, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let first = try await setup(runtime)
        _ = try await first.workspace("demo").run(.up, specs: ["app": offline], selected: [])
        try await first.shutdown()

        let handoff = ShutdownHandoff(home: home)
        try handoff.record(phase)
        for _ in 0..<3 {
            try ShutdownHandoff(home: home).beginAutomaticRecovery()
            try handoff.record(phase)
        }
        trace.mark("exhausted")
        try #require(throws: Problem.self) { try handoff.beginAutomaticRecovery() }
        trace.check("targets", expected: true, actual: try handoff.targets() == ["demo"])

        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let status = await next.handle(request(.health))
        let preview = await next.handle(request(.health))
        trace.check("status", expected: true, actual: status.stdout.contains("Pending shutdown"))
        trace.check("preview", expected: true, actual: preview.stdout.contains("Pending shutdown"))
        let all = Daemon.Reconciliation.networkChanged
        await network.interrupt(.offline)
        trace.mark("offline")
        trace.check("rejected", expected: true, actual: await next.reconcile(all).code != 0)
        trace.check("retained", expected: true, actual: try handoff.pending() == phase)
        await network.interrupt(nil)
        trace.mark("recover")
        trace.check("exit code", expected: 0, actual: Int(await next.reconcile(all).code))
        trace.check("cleared", expected: true, actual: try handoff.pending() == nil)
        try await next.shutdown()
    }

    private func runDamagedSibling(
        _ damage: RecoveryBoundary.Damage,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let healthy = Spec(image: image, command: ["run"], restart: .always)
        let child = Spec(image: image, command: ["run"], dependsOn: ["app"])
        let specs = ["app": offline, "child": child, "worker": healthy]
        _ = try await previous.workspace("demo").run(.up, specs: specs, selected: [])
        try await previous.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let config = try files.directory.appendingPathComponent("config.json")
        let backup = try Data(contentsOf: config)
        let original = try files.db.read { try $0.data(files.index) }
        switch damage {
        case .missingIndex: try files.db.update { try $0.write(files.index, nil) }
        case .index: try files.db.update { try $0.write(files.index, Data()) }
        case .config:
            try Data().write(to: config)
        }

        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let project = await daemon.workspace("demo")
        trace.mark("quarantine")
        trace.check("launches", expected: 4, actual: await runtime.launchRequests)
        let report = await daemon.handle(request(.health))
        trace.check("quarantined", expected: true, actual: report.stdout.contains("Quarantined"))
        let commands: [(String, Request.Command, Bool)] = [
            ("down", .project(.down, nil, []), false),
            ("child", .project(.start, nil, ["child"]), false),
            ("stop", .project(.stop, nil, ["worker"]), true),
            ("start", .project(.start, nil, ["worker"]), true),
        ]
        for (name, command, accepted) in commands {
            trace.check(name, expected: accepted, actual: await daemon.handle(request(command)).code == 0)
        }
        trace.check("recover", expected: false, actual: await daemon.reconcile(.project("demo")).code == 0)
        trace.check("launches", expected: 5, actual: await runtime.launchRequests)

        trace.mark("repair")
        try files.db.update { try $0.write(files.index, original) }
        try backup.write(to: config)
        let repair = await daemon.reconcile(.project("demo"))
        trace.check("exit code", expected: 0, actual: Int(repair.code))
        let worker = try await project.existing("worker")
        trace.check("running", expected: true, actual: await worker.state == .running)
        trace.check("launches", expected: 5, actual: await runtime.launchRequests)
        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        trace.check("restored", expected: 0, actual: Int(start.code))
        try await daemon.shutdown()
    }

    private func stageDeletion(_ first: Daemon, runtime: FakeRuntime) async throws -> ContainerFiles {
        _ = try await first.workspace("demo").run(.up, specs: ["app": offline], selected: [])
        try await first.shutdown()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        let change = NetworkChange(project: "demo", requests: [:])
        _ = try files.begin(change, deleting: ["app": record.id], declaration: nil)
        try files.recordStops([record])
        let controller = try Controller(files: files, runtime: runtime)
        let stopped = try await controller.stoppedTarget(for: change.id)
        try files.decide(change.id, stopped: [stopped], activating: [], leases: [:], declaration: nil)
        try files.simulateCompletion(change.id)
        return files
    }

    private func runRemovalCrash(
        _ cut: RecoveryBoundary.RemovalCut,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let files = try await stageDeletion(first, runtime: runtime)
        let journal = RetirementJournal(home: home)
        let intent = try #require(try journal.pending().first)
        let clock = ManualClock()
        for delay in [0, 3] {
            clock.advance(by: .seconds(delay))
            _ = try journal.claim(intent, automatic: true, clock: clock)
        }
        clock.advance(by: .seconds(10))
        let location = home
        let witness = home.appendingPathComponent("writer")

        trace.mark("interrupt-\(cut)")
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, cut = cut as RecoveryBoundary.RemovalCut] in
            let file = try ContainerFiles(home: location, project: "demo", service: "app")
            let journal = RetirementJournal(home: location)
            guard let saved = try journal.pending().first else {
                throw Problem("Missing deletion")
            }
            let clock = ManualClock(wallNow: try #require(saved.attempts.retryAt))
            switch cut {
            case .before: break
            case .reserved: _ = try journal.claim(saved, automatic: true, clock: clock)
            case .moved, .purged:
                guard let current = try journal.claim(saved, automatic: true, clock: clock) else {
                    throw Problem("Missing claim")
                }
                let decision = DeletionDecision(current)
                let retired = try decision.retire(in: file.root)
                if cut == .purged {
                    let moved = try journal.move(current)
                    _ = try retired.purge(matching: moved)
                }
            case .finished: try journal.purge(saved, automatic: true, clock: clock)
            }
            try terminateWriter(at: cut.rawValue, witness: location.appendingPathComponent("writer"))
        }

        try #require(try String(contentsOf: witness, encoding: .utf8) == cut.rawValue)
        let trash = files.root.appendingPathComponent(".deleting-\(intent.id)")
        trace.check(
            "trash",
            expected: cut == .moved,
            actual: FileManager.default.fileExists(atPath: trash.path)
        )
        // Keep the completion write unavailable through reopen to exercise
        // the explicit recovery path even when only the receipt is left.
        let blocked = cut == .purged ? try WriteInterruption(in: home, diskCleanup: .before) : nil
        let next = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await next.restore(StartupCleanup.run(in: home))
        let pending =
            try files.db.read { try $0.get(files.index) != nil }
            || !RetirementJournal(home: home).pending().isEmpty
        trace.mark("reopen")
        trace.check("pending", expected: cut.exhausted, actual: pending)
        try blocked?.remove()
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await next.handle(request(.project(.down, nil, ["app"])))
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check(
                "pending",
                expected: false,
                actual: try files.db.read { try $0.get(files.index) != nil }
            )
            trace.check("trash", expected: false, actual: FileManager.default.fileExists(atPath: trash.path))
            #expect(try RetirementJournal(home: home).pending().isEmpty)
            trace.check("launches", expected: 1, actual: await runtime.launchRequests)
        }
        try await next.shutdown()
    }

    private func runDiskBudget(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let first = try await setup(runtime)
        let files = try await stageDeletion(first, runtime: runtime)
        let receipt = try #require(try RetirementJournal(home: home).pending().first)
        let path = files.root.appendingPathComponent(receipt.id.description)
        let config = path.appendingPathComponent("config.json")
        let saved = try Data(contentsOf: config)
        // Invalid evidence prevents dispatch. Only a verified move that
        // actually fails should spend one of the three durable attempts.
        let journal = RetirementJournal(home: home)
        try Data().write(to: config)
        for _ in 0..<3 {
            let daemon = Daemon(
                home: home,
                runtime: runtime,
                catalog: await first.catalog,
                clock: ManualClock()
            )
            try await daemon.restore(StartupCleanup.run(in: home))
            try #require(try journal.pending() == [receipt])
            try #require(try StorageIdentity(in: path) == receipt.storage)
            try await daemon.shutdown()
        }

        try saved.write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path) }
        for attempt in 1...3 {
            let deadline = try journal.pending().first?.attempts.retryAt
            let daemon = Daemon(
                home: home,
                runtime: runtime,
                catalog: await first.catalog,
                clock: ManualClock(wallNow: deadline ?? Date())
            )
            try await daemon.restore(StartupCleanup.run(in: home))
            try #require(try journal.pending().first?.attempts.started == attempt)
            try #require(try StorageIdentity(in: path) == receipt.storage)
            try await daemon.shutdown()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        let manual = Daemon(home: home, runtime: runtime, catalog: await first.catalog)
        try await manual.restore(StartupCleanup.run(in: home))
        trace.mark("exhausted")
        let preview = await manual.handle(request(.health))
        trace.check("disk", expected: true, actual: FileManager.default.fileExists(atPath: path.path))
        trace.check("preview", expected: true, actual: preview.stdout.contains("exhausted"))
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await manual.handle(request(.project(.down, nil, ["app"])))
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("disk", expected: false, actual: FileManager.default.fileExists(atPath: path.path))
        }
        try await manual.shutdown()
    }


    private func runInterruptedWriters(
        _ first: RecoveryBoundary.Writer,
        cut: RecoveryBoundary.Cut,
        cold: Bool,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let project = await previous.workspace("demo")
        _ = try await project.run(.up, specs: ["a": offline, "b": offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        if cold { try await previous.shutdown() }
        let storage = try ContainerFiles(home: home, project: "demo", service: "b")
        let id = try #require(try storage.load()?.id)
        let declaration = NetworkChange(project: "demo", requests: [:], subnets: [try #require(lan.subnet)])
        let local = NetworkChange(project: "demo", requests: [:])
        let reservations = NetworkReservations([:], unattached: [lan])

        for writer in [first, first == .local ? .declaration : .local] {
            trace.mark("begin-\(writer)")
            switch writer {
            case .declaration:
                let request = try storage.begin(
                    declaration,
                    deleting: [:],
                    declaration: reservations,
                    participants: ["a"]
                )
                _ = try await runtime.networks.perform(.prepare(request))
            case .local:
                _ = try storage.begin(
                    local,
                    deleting: [:],
                    declaration: nil,
                    localTargets: ["b": id],
                    participants: ["b"]
                )
            }
        }
        for writer in cut.decisions {
            trace.mark("decide-\(writer)")
            let global = writer == .declaration
            try storage.decide(
                global ? declaration.id : local.id,
                activating: [],
                leases: [:],
                declaration: global ? reservations : nil
            )
        }

        trace.mark("interrupted")
        trace.check("operations", expected: 2, actual: try storage.pendingOperations().count)
        for writer in RecoveryBoundary.Writer.allCases {
            trace.check(
                "\(writer) committed",
                expected: cut.decisions.contains(writer),
                actual: try storage.committed(writer == .local ? local.id : declaration.id)
            )
        }
        let daemon = cold ? Daemon(home: home, runtime: runtime, catalog: await previous.catalog) : previous
        if cold { try await daemon.restore(StartupCleanup.run(in: home)) }
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let recovery = await daemon.reconcile(.project("demo"))
            trace.check("exit code", expected: 0, actual: Int(recovery.code))
            trace.check("operations", expected: 0, actual: try storage.pendingOperations().count)
            let state = try await runtime.networks.perform(.inspect)
            trace.check("transactions", expected: 0, actual: state.transactions.count)
            trace.check("launches", expected: 2, actual: await runtime.launchRequests)
            trace.check("worker identity", expected: true, actual: try storage.load()?.id == id)
            let committed = cut.decisions.contains(.declaration)
            trace.check(
                "reservation",
                expected: committed,
                actual: try storage.reservations() == reservations
            )
            trace.check("declaration", expected: committed, actual: state.declarations["demo"] != nil)
        }
        try await daemon.shutdown()
    }
}
