import Domain
import Foundation
import LocalAPI
import TestModel
import TestSupport
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = LogVerificationScope
private typealias Effect = LogRecovery.Effect
private typealias Probe = EffectProbe<Effect>
private typealias Delivery = Probe.Delivery
private typealias Graph = FiniteExploration<LogRecovery, LogRecovery.Input, Delivery>


/// The same postconditions apply to an in-memory write and the SQLite/file adapter.
private struct LogContents: Equatable {
    var stdout = false
    var stderr = false
    var checkpoint = true

    mutating func apply(_ effect: Effect) {
        switch effect {
        case .restoreOutput: stdout = true
        case .restoreError: stderr = true
        case .clearCheckpoint: checkpoint = false
        }
    }

    static func expected(at effect: Effect, delivery: Delivery) -> Self {
        let changed = delivery != .before
        switch effect {
        case .restoreOutput: return Self(stdout: changed)
        case .restoreError: return Self(stdout: true, stderr: changed)
        case .clearCheckpoint: return Self(stdout: true, stderr: true, checkpoint: !changed)
        }
    }

    func verify(_ effect: Effect, _ delivery: Delivery) throws {
        guard self == Self.expected(at: effect, delivery: delivery) else {
            throw Problem("Unexpected durable logs after \(effect) / \(delivery): \(self)")
        }
    }
}


private enum LogExploration {
    static func verify(_ step: Graph.Step) throws -> LogRecovery {
        let decision = step.state.decide(step.input)
        switch (Scope.expected(step.state, step.input), decision) {
        case (.allow, .allow), (.deny, .deny):
            return step.state
        case (.write(let required, let next), .perform(let actual)) where required == actual:
            return try apply(step, effect: required, next: next)
        default:
            throw Problem("Unexpected decision \(decision)")
        }
    }

    private static func apply(_ step: Graph.Step, effect: Effect, next: LogRecovery) throws -> LogRecovery {
        var probe = Probe(effect, delivery: step.outcome)
        var state = step.state
        var contents = LogContents.expected(at: effect, delivery: .before)
        do {
            let advanced = try state.advance { operation in
                try probe.perform(operation) { contents.apply(operation) }
            }
            guard advanced, state == next, step.outcome == .success else {
                throw Problem("Unexpected completion: \(state)")
            }
        } catch is Probe.Interrupted {
            guard step.outcome != .success, state == step.state else {
                throw Problem("Advanced without proof")
            }
            state = LogRecovery(hasCheckpoint: contents.checkpoint)
        }

        guard probe.reached, probe.applied == (step.outcome != .before) else {
            throw Problem("Missed injection at \(effect)")
        }
        try contents.verify(effect, step.outcome)
        if step.outcome != .success {
            let expected = Scope.reopened(step.state, after: effect, delivery: step.outcome)
            guard state == expected else { throw Problem("Unsafe recovery: \(state)") }
        }
        return state
    }
}


struct LogRecoveryTests {
    @Test func exploreEveryDeclaredEdge() throws {
        try Scope.verifyExploration(
            from: [LogRecovery(hasCheckpoint: true)],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .deny: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: LogExploration.verify
        )
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func durableContract(_ effect: Effect, _ delivery: Delivery) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await LogFixture(home: home)
        let contract = try Evidence.Trial([Scope.contract(effect, delivery)])

        try fixture.run(until: effect, delivery: delivery)
        let contents = try fixture.contents()
        try contents.verify(effect, delivery)
        if contents.checkpoint {
            try #require(throws: Problem.self) { try fixture.files.openLogs() }
            try #require(throws: Problem.self) { try fixture.files.checkAdmission(stopped: nil) }
            try #require(throws: Problem.self) { try fixture.files.checkAdmission(stopped: ContainerID()) }
        }
        try contract.finish(.passed)

        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        try reopened.resumeLogRollback()
        try reopened.resumeLogRollback()
        try reopened.checkAdmission(stopped: fixture.id)
        let (out, err) = try reopened.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try out.readToEnd() == fixture.previous)
        try #require(try err.readToEnd() == fixture.previous)
        try #require(try !ContainerFiles.hasUnpublishedLogs(in: home))
        if delivery != .success {
            try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed)
        }
    }
}


private struct LogFixture {
    let files: ContainerFiles
    let id: ContainerID
    let output: URL
    let errorLog: URL
    let previous = Data("published".utf8)
    let appended = Data("published+pending".utf8)

    init(home: URL) async throws {
        let runtime = FakeRuntime()
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        let staged = try await files.prepare(boot, runtime: runtime)
        let saved = try files.activatedFixture(staged)
        id = saved.id
        output = try files.directory.appendingPathComponent("stdout.log")
        errorLog = try files.directory.appendingPathComponent("stderr.log")
        for url in [output, errorLog] { try previous.write(to: url) }
        try files.checkpointLogs(saved)
        for url in [output, errorLog] {
            let writer = try FileHandle(forWritingTo: url)
            try writer.write(contentsOf: appended)
            try writer.close()
        }
    }

    func contents() throws -> LogContents {
        func restored(_ url: URL) throws -> Bool {
            let data = try Data(contentsOf: url)
            guard data == previous || data == appended else { throw Problem("Unexpected log content") }
            return data == previous
        }
        return try LogContents(
            stdout: restored(output),
            stderr: restored(errorLog),
            checkpoint: ContainerFiles.hasUnpublishedLogs(in: files.home)
        )
    }

    func run(until target: Effect, delivery: Delivery) throws {
        var attempt = try #require(try LogRestoration(files, id: id))
        let order: [Effect] = [.restoreOutput, .restoreError, .clearCheckpoint]
        for operation in order {
            guard operation == target else {
                try attempt.advance()
                continue
            }
            if delivery == .before {
                try prevent(target) { try attempt.advance() }
            } else {
                try attempt.advance()
                if delivery == .success { try #require(attempt.finished == (target == .clearCheckpoint)) }
            }
            // Discard the attempt at the cut. Only durable facts survive.
            return
        }
        throw Problem("Unclassified log effect: \(target)")
    }

    private func prevent(_ effect: Effect, _ attempt: () throws -> Void) throws {
        switch effect {
        case .restoreOutput, .restoreError:
            let url = effect == .restoreOutput ? output : errorLog
            let held = url.appendingPathExtension("held")
            try FileManager.default.moveItem(at: url, to: held)
            defer { try? FileManager.default.moveItem(at: held, to: url) }
            try #require(throws: Problem.self, performing: attempt)
        case .clearCheckpoint:
            let fault = try WriteInterruption(logRollback: files.home)
            defer { try? fault.remove() }
            let failure = try #require(throws: Problem.self, performing: attempt)
            try #require(fault.observed(failure.description))
        }
    }
}


extension RecoveryContractTests {
    @Test(arguments: [Action.up, .start])
    func logRollbackMustFinishBeforeTheNextWriter(_ action: Action) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/reassessment/log rollback/\(action)"])
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        let app = try await project.existing("app")
        let log = try files.directory.appendingPathComponent("stdout.log")
        let previous = Data("published".utf8)
        try previous.write(to: log)

        let worker = Spec(image: image, command: ["fail-boot"], dependsOn: ["app"])
        await runtime.pauseNextLaunch(after: 1)
        let group = Task {
            try await project.run(.up, specs: ["app": offline, "worker": worker], selected: [])
        }
        try await runtime.waitForLaunch()
        let writer = try FileHandle(forWritingTo: log)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("unpublished".utf8))
        try writer.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: log.path)
        await runtime.resumeLaunch()
        try await #require(throws: Problem.self) { try await group.value }
        try #require(try ContainerFiles.hasUnpublishedLogs(in: home))

        if action == .start {
            let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
            try #require(stop.code == 0)
            let health = await daemon.handle(request(.health))
            try #require(!health.stdout.contains("demo: Healthy"))
            let recovery = await daemon.reconcile(.project("demo"))
            try #require(recovery.code != 0)
            try #require(try ContainerFiles.hasUnpublishedLogs(in: home))
        }
        let command = request(.project(action, action == .up ? ["app": offline] : nil, ["app"]))
        let attempts = await runtime.launchRequests
        let blocked = await daemon.handle(command)
        try #require(blocked.code != 0)
        try #require(await runtime.launchRequests == attempts)
        try await #require(throws: Problem.self) { try await app.openLogs() }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
        if action == .start {
            let repaired = await daemon.reconcile(.project("demo"))
            try #require(repaired.code == 0, "\(repaired.stderr)")
            try #require(try !ContainerFiles.hasUnpublishedLogs(in: home))
            _ = try await app.openLogs()
        }
        let retry = await daemon.handle(command)
        try #require(retry.code == 0, "\(retry.stderr)")
        #expect(await runtime.launchRequests == attempts + 1)
        #expect(try !ContainerFiles.hasUnpublishedLogs(in: home))
        let (_, out, err) = try await app.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try out.readToEnd() == previous)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
