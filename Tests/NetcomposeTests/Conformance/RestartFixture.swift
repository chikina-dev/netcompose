import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestModel

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private enum Order { case stopFirst, deadlineFirst, concurrent }

private struct RestartFixture {
    let fixture = RecoveryContractTests()
    let runtime = FakeRuntime()
    let clock = ManualClock()
    var files: ContainerFiles {
        get throws { try ContainerFiles(home: fixture.home, project: "demo", service: "worker") }
    }

    func until(_ ready: () async throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while try await !ready() {
            guard ContinuousClock.now < end else {
                throw ModelViolation.invalid("timeout waiting for real effect")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func stop(_ daemon: Daemon) async throws {
        let result = await daemon.handle(fixture.request(.project(.stop, nil, ["worker"])))
        guard result.code == 0 else { throw ModelViolation.invalid(result.stderr) }
    }

    func fire(_ member: Controller, fault: WriteInterruption?) async throws {
        guard clock.pending > 0 else { throw ModelViolation.invalid("missing alarm") }
        clock.advance(by: .seconds(40))
        if let fault {
            try await until { await fault.observed(member.failure ?? "") && clock.pending > 0 }
        } else {
            try await until { await runtime.launchRequests == 2 }
        }
        try await Controller.withMutations([member]) { _ in }
    }

    func sample(_ c: Controller, _ id: ContainerID, expected: UUID? = nil) async throws -> RestartState.View {
        let history = try files.restartHistory(id)
        let manual = try files.load()?.manuallyStopped == true
        let status = await c.status
        let deferred = try files.db.read { try $0.keys("pending-exits").contains(id.description) }
        // The model asks whether the observed exit7 is still durable.
        // A later administrative stop may also have recorded the replacement's exit.
        let saved = history.lastExit?.generation == expected ? history.lastExit : history.consumedExit
        return await RestartState.View(
            tries: history.attempts,
            launches: runtime.launchRequests,
            running: status.state == .running,
            saved: saved?.code == 7 && saved?.generation == expected,
            manual: manual,
            scheduled: status.restartPending,
            handoff: deferred
        )
    }

    func perform(_ e: ModelEdge<RestartState>, _ c: Controller, _ d: Daemon, order: Order) async throws {
        let fault: WriteInterruption?
        switch (e.action, e.outcome) {
        case (.exit7, .before), (.save, .before), (.shutdown, .before),
            (.exit7, .after), (.save, .after), (.shutdown, .after):
            fault = try WriteInterruption(
                exitIn: fixture.home,
                service: "worker",
                timing: e.outcome == .before ? .before : .after
            )
        case (.dispatch, .before), (.dispatch, .after):
            fault = try WriteInterruption(
                in: fixture.home,
                retryAttempt: e.outcome == .before ? .before : .after
            )
        default: fault = nil
        }
        defer { try? fault?.remove() }
        switch e.action {
        case .launch: throw ModelViolation.invalid("unexpected launch")
        case .exit7:
            guard let guest = await runtime.current else { throw ModelViolation.invalid("no guest") }
            await guest.exit(7)
            try await until { await c.state == .exited }
            try await Controller.withMutations([c]) { _ in }
            if let fault {
                guard fault.observed(await c.failure ?? "") else {
                    throw ModelViolation.invalid("exit fault not reached")
                }
            }
            if e.source.attempts == 0 || fault != nil { try await until { clock.pending > 0 } }
        case .save:
            let owner = try files.load()?.id
            let previous = try owner.flatMap { try files.restartHistory($0).lastExit }
            clock.advance(by: .seconds(40))
            if let fault {
                try await until { await fault.observed(c.failure ?? "") && clock.pending > 0 }
            } else if let owner {
                try await until { try files.restartHistory(owner).lastExit != previous }
                try await Controller.withMutations([c]) { _ in }
                if await c.hasRestartDeadline { try await until { clock.pending > 0 } }
            }
        case .dispatch: try await fire(c, fault: fault)
        case .stop: try await stop(d)
        case .shutdown:
            do {
                try await d.shutdown()
                if fault != nil {
                    throw ModelViolation.invalid("reported successful shutdown without a save")
                }
            } catch {
                guard let fault, fault.observed(String(describing: error)) else { throw error }
            }
        case .replay: try StartupCleanup.run(in: fixture.home)
        case .read: break
        case .stopAndDeadline:
            // Race the first policy retry only. Jumping past the admission
            // timeout adds a third outcome outside this two-way model.
            let delay = Duration.milliseconds(100)
            try await clock.waitForAlarm(in: delay)
            switch order {
            case .stopFirst:
                try await stop(d)
                clock.advance(by: delay)
            case .deadlineFirst:
                try await fire(c, fault: nil)
                try await stop(d)
            case .concurrent:
                let scheduler = clock
                let timer = Task.detached { scheduler.advance(by: delay) }
                try await stop(d)
                await timer.value
            }
        }
    }

    func replay(_ path: [ModelEdge<RestartState>], order: Order) async throws -> RestartRun {
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.setup(runtime, clock: clock)
        do {
            let spec = Spec(image: fixture.image, command: ["run"], restart: .onFailure(1))
            let launch = await daemon.handle(fixture.request(.project(.up, ["worker": spec], [])))
            guard launch.code == 0 else { throw ModelViolation.invalid(launch.stderr) }
            let c = try await daemon.workspace("demo").existing("worker")
            guard let id = try files.load()?.id else { throw ModelViolation.invalid("no disk") }
            var trace = try await RestartRun(
                target: order == .concurrent ? nil : path.last?.key,
                initial: sample(c, id)
            )
            var exitGeneration: UUID?
            for e in path {
                if e.action == .exit7 {
                    guard let attempt = await c.interfaceSnapshot?.0 else {
                        throw ModelViolation.invalid("unobserved generation before exit")
                    }
                    exitGeneration = attempt
                }
                try await perform(e, c, daemon, order: order)
                if e.action == .stopAndDeadline {
                    let manual = try files.load()?.manuallyStopped == true
                    let stop = await RestartStopView(manual: manual, running: c.state == .running)
                    trace.steps.append(RestartMeasurement(e.action, e.outcome, .stopResult(stop)))
                    try await Controller.withMutations([c]) { _ in }
                    trace.steps.append(
                        try await RestartMeasurement(
                            .read,
                            .ok,
                            .snapshot(sample(c, id, expected: exitGeneration))
                        )
                    )
                } else {
                    trace.steps.append(
                        try await RestartMeasurement(
                            e.action,
                            e.outcome,
                            .snapshot(sample(c, id, expected: exitGeneration))
                        )
                    )
                }
            }
            if !path.contains(where: { $0.action == .shutdown }) { try await daemon.shutdown() }
            return trace
        } catch {
            try? await daemon.shutdown()
            throw error
        }
    }
}

extension ModelGraph where N == RestartState {
    func recordRestart() async throws -> RestartCapture {
        var runs = [RestartRun]()
        for edge in edges {
            let path = path(to: edge)
            let order: Order =
                path.first(where: { $0.action == .stopAndDeadline })?.target.attempts == 1
                ? .deadlineFirst : .stopFirst
            runs.append(try await RestartFixture().replay(path, order: order))
        }
        guard let race = edges.first(where: { $0.action == .stopAndDeadline }) else {
            throw ModelViolation.invalid("no race")
        }
        for _ in 0..<30 { runs.append(try await RestartFixture().replay(path(to: race), order: .concurrent)) }
        return RestartCapture(model: RestartState.model, version: 3, runs: runs)
    }
}
