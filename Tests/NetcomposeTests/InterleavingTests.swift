import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test(arguments: Interleaving.required)
    func conflictingLifecycles(_ input: Interleaving) async throws {
        try await RecordedScenario.race(input).verify()
    }

    func runRace(_ input: Interleaving, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InFlightNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let specs = ["app": connected, "peer": connected]
        _ = try await project.run(.up, specs: specs, selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        let original = try #require(try files.load())
        let before = try await network.snapshot()
        let peer = Owner(project: owner.project, service: "peer")
        let live = try #require(before.bindings[peer])
        trace.mark("interleave")

        switch input {
        case .stop(let stage):
            try await runStopRace(stage, daemon: daemon, network: network, files: files, trace: &trace)
            trace.check("launches", expected: stage.sent ? 3 : 2, actual: await runtime.launchRequests)

        case .remove(let stage, let loseReply):
            let old = try #require(before.bindings[owner])
            let point: ShutdownScenario.Boundary = stage == .beforeDecision ? .prepare : .commit
            let pause: RecoveryScenario.Timing = stage == .decided ? .before : .after
            try await network.arm(signal(point, pause, lost: loseReply))
            let down = request(.project(.down, nil, ["app"]))
            let task = Task { await daemon.handle(down) }
            try await network.waitUntilHeld()
            let operation = try? files.pendingOperation()
            await network.deliver()
            let result = await task.value
            trace.check("reached", expected: true, actual: operation != nil)
            trace.check("decided", expected: stage != .beforeDecision, actual: operation?.committed == true)
            trace.check("lost", expected: loseReply, actual: await network.dropped)
            let rejected = stage == .beforeDecision && loseReply
            trace.check("rejected", expected: rejected, actual: result.code != 0)
            if rejected {
                trace.check("prior owner", expected: true, actual: try files.load()?.id == original.id)
                try #require(await daemon.handle(down).code == 0)
            }
            _ = try await project.run(.up, specs: specs, selected: ["app"])
            let current = try #require(try files.load())
            trace.check("new disk", expected: true, actual: current.id != original.id)
            let after = try await network.snapshot()
            let binding = try #require(after.bindings[owner])
            trace.check("new binding", expected: true, actual: binding != old)
            try await #require(throws: Problem.self) { try await network.perform(.detach(old)) }
            _ = try await network.perform(.release(old.lease))
            if let operation { _ = try? await network.perform(.commit(operation.change.id)) }
            try #require(throws: Problem.self) { try files.remove(original) }
            trace.check("retained", expected: true, actual: try files.load()?.id == current.id)
            trace.check("active", expected: true, actual: try await network.snapshot().isActive(binding))
        }

        let launches = await runtime.launchRequests
        let settled = try await network.snapshot()
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let result = await daemon.reconcile(.project("demo"))
            trace.check("exit code", expected: 0, actual: Int(result.code))
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
            let state = try await network.snapshot()
            trace.check("stable", expected: true, actual: state.bindings == settled.bindings)
            trace.check("peer", expected: true, actual: state.isActive(live))
            trace.check("launches", expected: launches, actual: await runtime.launchRequests)
        }
        try await daemon.shutdown()
    }

    private func signal(
        _ point: ShutdownScenario.Boundary,
        _ pause: RecoveryScenario.Timing,
        lost: Bool = false
    ) throws -> ShutdownScenario {
        try #require(
            ShutdownScenario.required.first {
                $0.boundary == point && $0.pause == pause && $0.loseReply == lost
            }
        )
    }

    private func pauseRestart(_ stage: Interleaving.Restart) throws -> ShutdownScenario? {
        switch stage {
        case .admission: try signal(.inspect, .before)
        case .detached: try signal(.detach, .after)
        case .dispatched: try signal(.attach, .before)
        case .activated: try signal(.activate, .after)
        case .completed: nil
        }
    }

    private func runStopRace(
        _ stage: Interleaving.Restart,
        daemon: Daemon,
        network: InFlightNetwork,
        files: ContainerFiles,
        trace: inout RecordedTrace
    ) async throws {
        let restart = request(.project(.restart, nil, ["app"]))
        let stop = request(.project(.stop, nil, ["app"]))
        if let cut = try pauseRestart(stage) {
            await network.arm(cut)
        } else {
            try #require(await daemon.handle(restart).code == 0)
        }

        let result: Int32
        if stage == .completed {
            trace.check(
                "reached",
                expected: true,
                actual: try await network.snapshot().bindings[owner] != nil
            )
            result = await daemon.handle(stop).code
        } else {
            let running = Task { await daemon.handle(restart) }
            try await network.waitUntilHeld()
            let stopping = Task { await daemon.handle(stop) }
            let deadline = ContinuousClock.now + .seconds(5)
            while (try? files.load()?.manuallyStopped) != true && ContinuousClock.now < deadline {
                await Task.yield()
            }
            let reached = try? files.load()?.manuallyStopped
            await network.deliver()
            trace.check("reached", expected: true, actual: reached == true)
            trace.check("interrupted", expected: true, actual: await running.value.code != 0)
            result = await stopping.value.code
        }
        trace.check("stop", expected: 0, actual: Int(result))
        trace.check("stop intent", expected: true, actual: try files.load()?.manuallyStopped == true)
        trace.check("detached", expected: true, actual: try await network.snapshot().bindings[owner] == nil)
    }
}


extension RecoveryContractTests {
    @Test(.serialized, arguments: StopCrash.required)
    func processDeathAroundStopIntent(_ input: StopCrash) async throws {
        try await RecordedScenario.stopCrash(input).verify()
    }

    func runStopCrash(_ input: StopCrash, trace: inout RecordedTrace) async throws {
        let location = home
        defer { try? FileManager.default.removeItem(at: location) }
        let cut = try pauseRestart(input.stage)
        let spec = connected
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [
                location = location as URL, input = input as StopCrash, spec = spec as Spec,
                cut = cut as ShutdownScenario?
            ] in
            let channel = InFlightNetwork()
            let runtime = FakeRuntime(networkService: channel)
            let project = Workspace(
                project: "demo",
                home: location,
                runtime: runtime,
                launches: LaunchScope()
            )
            _ = try await project.run(.up, specs: ["app": spec, "peer": spec], selected: [])
            if let cut { await channel.arm(cut) }
            let task = Task { try await project.run(.restart, selected: ["app"]) }
            if cut != nil {
                try await channel.waitUntilHeld()
            } else {
                _ = try await task.value
            }
            if input.recorded { try await project.interruptRestart(["app"]) }
            try terminateWriter(at: input.id, witness: location.appendingPathComponent("writer"))
        }

        let witness = try String(contentsOf: location.appendingPathComponent("writer"), encoding: .utf8)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let saved = try #require(try files.load())
        trace.mark("interrupt")
        trace.check("reached", expected: true, actual: witness == input.id)
        trace.check("manual", expected: input.recorded, actual: saved.manuallyStopped)
        trace.check(
            "stop recorded",
            expected: input.recorded,
            actual: try files.interruptedStops().contains(saved.id)
        )

        let runtime = FakeRuntime()
        let daemon = try await makeDaemon(runtime)
        try await daemon.restore(StartupCleanup.run(in: home))
        let workspace = await daemon.workspace("demo")
        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let output = await daemon.reconcile(.project("demo"))
            trace.check("exit code", expected: 0, actual: Int(output.code))
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)
            trace.check("launches", expected: input.resume ? 1 : 0, actual: await runtime.launchRequests)
            let app = try await workspace.existing("app")
            let peer = try await workspace.existing("peer")
            trace.check("running", expected: input.resume, actual: await app.state == .running)
            trace.check("peer stopped", expected: true, actual: await peer.state == .stopped)
            trace.check("manual", expected: input.recorded, actual: try files.load()?.manuallyStopped == true)
        }
        try await daemon.shutdown()
    }
}
