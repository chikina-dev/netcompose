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

extension RecoveryContractTests {
    func runInterruptedActivation(
        _ event: RecoveryBoundary.RestartEvent,
        timing: RecoveryScenario.Timing,
        trace: inout RecordedTrace
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: .onFailure(1), networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let app = try await project.existing("app")
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())

        trace.mark("interrupted")
        let input = try #require(
            RecoveryScenario.required.first {
                $0.operation == .restart && $0.primary.effect == .activateRecord
                    && $0.primary.timing == timing && $0.secondary == nil
            }
        )
        let fault = try #require(try DatabaseFault(in: home, fault: input.primary))
        let result = await daemon.handle(request(.project(.restart, nil, ["app"])))
        try fault.remove()
        trace.check("injected", expected: true, actual: fault.observed(result.stderr))
        trace.check("launches", expected: 2, actual: await runtime.launchRequests)
        let state = try await runtime.networks.perform(.inspect)
        let binding = try #require(state.bindings[owner])
        try #require(try files.restartIntent(record.id) == .dispatched(binding.id))

        let reconciliation = Daemon.Reconciliation.project("demo")
        trace.mark(event.rawValue)
        switch event {
        case .wrongAttempt, .missingBinding:
            let saved = try files.db.read { try $0.get(files.index) }
            if event == .wrongAttempt {
                var altered = try #require(saved)
                altered.restart = .dispatched(UUID())
                try files.db.update { try $0.put(files.index, altered) }
            } else {
                try await runtime.networks.perform(.detach(binding))
            }
            let blocked = await daemon.reconcile(reconciliation)
            trace.check("blocked", expected: true, actual: blocked.code != 0)
            trace.check("hidden", expected: true, actual: await app.state == .starting)
            if event == .wrongAttempt {
                try #require(throws: Problem.self) { try files.restartIntent(record.id) }
            }
            let retained = try files.db.read { try $0.get(files.index)?.restart }
            trace.check("intent", expected: true, actual: retained != nil)
            trace.check("launches", expected: 2, actual: await runtime.launchRequests)
            if event == .wrongAttempt {
                try files.db.update { try $0.put(files.index, saved) }
            } else {
                try await runtime.networks.perform(.attach(binding))
                try await runtime.networks.perform(.activate(binding))
            }
        case .manualStop:
            let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
            trace.check("exit code", expected: 0, actual: Int(stop.code))
        case .exitSuccess, .deadlineFirst, .recoveryFirst:
            let guest = try #require(await runtime.current)
            await guest.exit(event == .exitSuccess ? 0 : 1)
            try await waitForExit(app)
            if event != .exitSuccess { try await clock.waitForAlarm(in: .milliseconds(100)) }
            if event == .deadlineFirst {
                clock.advance(by: .milliseconds(100))
                try await waitForExit(app, pending: false)
                trace.check("launches", expected: 2, actual: await runtime.launchRequests)
            }
        }

        let retry = event == .deadlineFirst || event == .recoveryFirst
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await daemon.reconcile(reconciliation)
            if output.code != 0 { Issue.record("Reconciliation pass \(pass) failed: \(output.stderr)") }
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
            if pass == 1 && event == .recoveryFirst {
                trace.check("before deadline", expected: 2, actual: await runtime.launchRequests)
                clock.advance(by: .milliseconds(100))
            }
            if pass == 1 && retry && output.code == 0 {
                try await waitForExit(app, pending: false)
            }
            let running = event != .manualStop && event != .exitSuccess
            trace.check("running", expected: running, actual: await app.state == .running)
            trace.check("launches", expected: retry ? 3 : 2, actual: await runtime.launchRequests)
        }
        if retry, await runtime.launchRequests == 3 {
            trace.mark("retry exhausted")
            let replacement = try #require(await runtime.current)
            await replacement.exit(1)
            try await waitForExit(app)
            trace.check("timers", expected: 0, actual: clock.pending)
        }
        try await daemon.shutdown()
    }

    private func waitForExit(_ app: Controller, pending: Bool? = nil) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let pending {
                if await app.hasPendingDelivery == pending {
                    try await Controller.withMutations([app]) { _ in }
                    return
                }
            } else if await app.state == .exited {
                return
            }
            await Task.yield()
        }
        throw Problem("Guest exit or timer delivery not observed")
    }
}
