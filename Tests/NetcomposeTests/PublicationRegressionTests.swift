import Domain
import Foundation
import NetworkAPI
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor RetryPublication: NetworkService {
    private let manager = FakeRuntime().networks
    private var activations = 0
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: Bool { gate != nil }
    private(set) var detached = false

    func release() {
        gate?.resume()
        gate = nil
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .activate = command { activations += 1 }
        if case .inspect = command, activations == 2, gate == nil {
            activations += 1
            await withCheckedContinuation { gate = $0 }
        }
        let result = try await manager.perform(command)
        if case .detach = command, gate != nil { detached = true }
        return result
    }
}


extension LifecycleRegressionTests {
    enum DecisionBoundary: String, CaseIterable, Sendable {
        case beforeDecision, lostCommitReply, published
    }

    @Test(arguments: DecisionBoundary.allCases)
    func stopOnlyWithdrawsAnUndecidedBatch(_ boundary: DecisionBoundary) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/batch/\(boundary.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let peer = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        try await send(.project(.up, ["resident": fixture.offline], []), to: daemon)
        let resident = try #require(await runtime.current)
        let specs = ["resident": fixture.offline, "a": fixture.offline, "z": fixture.connected]
        let up = fixture.request(.project(.up, specs, []))
        let stop = fixture.request(.project(.stop, nil, ["z"]))

        switch boundary {
        case .beforeDecision:
            await runtime.pauseNextLaunch(after: 1)
            let group = Task { await daemon.handle(up) }
            try await runtime.waitForLaunch()
            let created = await runtime.guests.filter { $0.key.service != "resident" }
            try #require(created.count == 1)
            let stopping = Task { await daemon.handle(stop) }
            do {
                try await waitFor("overlapping stop") { await runtime.pausedLaunchWasCancelled }
            } catch {
                await runtime.resumeLaunch()
                throw error
            }
            await runtime.resumeLaunch()
            #expect(await group.value.code != 0)
            _ = await stopping.value
            let names = try ContainerFiles.existing(in: home, project: "demo").map(\.service)
            #expect(names == ["resident"])
            for (owner, guest) in created {
                #expect(await guest.code != nil, "Unretired candidate: \(owner.service)")
            }
            #expect(await runtime.guests.count == 2)
            #expect(await resident.code == nil)

        case .lostCommitReply, .published:
            if boundary == .lostCommitReply { await peer.interrupt(.commit) }
            let result = await daemon.handle(up)
            try #require(result.code == (boundary == .published ? 0 : 2), "\(result.stderr)")
            await peer.interrupt(nil)
            let stopped = await daemon.handle(stop)
            #expect(stopped.code == 0, "\(stopped.stderr)")
            if boundary == .lostCommitReply {
                try await clock.waitForAlarm(in: .seconds(1))
                let pending = await daemon.confirmations
                clock.advance(by: .seconds(1))
                try await daemon.waitForConfirmations(Set(pending.keys))
            }
            let response = try await send(.status, to: daemon)
            #expect(response.stdout.contains("a\trunning"))
            #expect(response.stdout.contains("z\tstopped"))
            #expect(await runtime.launchRequests == 3)
        }
        try #require(await resident.code == nil)
        try #require(try app.pendingOperations().isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func stopAfterFailedExitWriteCannotStrandTheGroup() async throws {
        let trial = try Evidence.Trial(["boundary/executed/exit/stop before publication"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let affected = Owner(project: "demo", service: "z")
        await peer.interrupt(.up, owner: affected)
        let spec = ["a": fixture.offline, "z": fixture.connected]
        let pending = await daemon.handle(fixture.request(.project(.up, spec, [])))
        try #require(pending.code == 2, "\(pending.stderr)")
        try #require(try app.pendingOperation()?.committed == true)

        let z = try await daemon.workspace("demo").existing("z")
        let guest = try #require(await runtime.guests[affected])
        let fault = try WriteInterruption(restartHistoryIn: home, service: "z")
        await guest.exit(7)
        try await waitFor("exit write failure") { await fault.observed(z.failure ?? "") }
        try fault.remove()
        try await send(.project(.stop, nil, ["z"]), to: daemon)

        let result = await daemon.handle(fixture.request(.project(.down, nil, [])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try app.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    enum ExitCut: String, CaseIterable, Sendable {
        case write = "independent before publication"
        case writeThenPublication = "publication after exit saved"
        case publication = "publication after immediate exit"
        case writeThenStop = "stop before exit saved"
        case removeDependency = "removed dependency before stop"

        var stopping: Bool { self == .writeThenStop || self == .removeDependency }
    }

    @Test(arguments: ExitCut.allCases)
    func independentExitBeforePublicationRetainsItsWrite(_ cut: ExitCut) async throws {
        let interruptPublication = cut == .publication || cut == .writeThenPublication
        let rule = cut.rawValue
        let trial = try Evidence.Trial(["boundary/executed/exit/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RetryPublication()
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(2),
            networks: fixture.connected.networks,
            dependsOn: cut == .removeDependency ? ["db"] : []
        )
        var specs = ["app": spec]
        if cut == .removeDependency { specs["db"] = fixture.offline }
        try await send(.project(.up, specs, []), to: daemon)
        let c = try await daemon.workspace("demo").existing("app")
        let initial = try #require(await runtime.guests[fixture.owner])
        await initial.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitFor("second launch pending publication") { await peer.waiting }
        let folder = try app.directory
        let path = folder.appendingPathComponent("config.json")
        let original = home.appendingPathComponent("prior-config")
        if cut.stopping {
            try Data("guest output".utf8).write(to: folder.appendingPathComponent("stdout.log"))
            try Data().write(to: folder.appendingPathComponent("stderr.log"))
        }
        let fault = cut == .publication ? nil : try WriteInterruption(restartHistoryIn: home, service: "app")
        do {
            let second = try #require(await runtime.guests[fixture.owner])
            try #require(second !== initial)
            await second.exit(7)
            try await waitFor("second VM retired") { await peer.detached }
        } catch {
            await peer.release()
            throw error
        }
        if cut == .publication { try FileManager.default.moveItem(at: path, to: original) }
        await peer.release()
        if let fault {
            try await waitFor("second exit write failure") { await fault.observed(c.failure ?? "") }
            try fault.remove()
            try await Controller.withMutations([c]) { _ in }
            if cut == .writeThenPublication { try FileManager.default.moveItem(at: path, to: original) }
            if cut == .removeDependency {
                let removed = await daemon.handle(fixture.request(.project(.down, nil, ["db"])))
                try #require(removed.code == 0)
            }
            if cut.stopping {
                _ = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
            }
            try await clock.waitForAlarm(in: .milliseconds(100))
            clock.advance(by: .milliseconds(100))
        }

        if cut.stopping {
            let id = try #require(try app.load()?.id)
            for _ in 0..<3 { _ = await daemon.review(.container(fixture.owner, id)) }
            try await waitFor("terminal log reader") {
                try await LogSource.canFinishFollowing([LogSource(controller: c)])
            }
            try #require(try app.load()?.manuallyStopped == true)
            try #require(try app.restartHistory(id).lastExit?.code == 7)
            let (_, stdout, stderr) = try await c.openLogs()
            try #require(try stdout.readToEnd() == Data("guest output".utf8))
            try stdout.close()
            try stderr.close()
            try #require(await runtime.launchRequests == specs.count + 1)
            try await daemon.shutdown()
            try trial.finish(.passed)
            return
        }
        try await clock.waitForAlarm(in: .milliseconds(200))
        if interruptPublication {
            try await Controller.withMutations([c]) { _ in }
            try #require(await c.obligations.contains(.decision))
            try #require(await runtime.launchRequests == specs.count + 1)
            try FileManager.default.moveItem(at: original, to: path)
        }
        let id = try #require(try app.load()?.id)
        let history = try app.restartHistory(id)
        try #require(history.lastExit?.code == 7 && history.attempts == 1)
        try #require(history.unconsumed != nil && history.dispatched == nil)
        clock.advance(by: .milliseconds(200))
        if interruptPublication {
            let key = ReconciliationTarget.container(fixture.owner, id)
            for _ in 0..<3 { _ = await daemon.review(key) }
            try #require(await !c.obligations.contains(.decision))
        }
        try await waitFor("one replacement after the saved exit") { await runtime.launchRequests == 3 }
        try await Controller.withMutations([c]) { _ in }
        try #require(try app.restartHistory(id).attempts == 2)
        try #require(await c.state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func statusReadCrossingEnrollmentHasOnePublicationVersion() async throws {
        let trial = try Evidence.Trial(["boundary/executed/publication/scan before enrollment"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let up = fixture.request(.project(.up, ["a": fixture.offline, "z": fixture.offline], []))
        try #require(await daemon.handle(up).code == 0)
        try await send(.project(.stop, nil, []), to: daemon)
        let workspace = await daemon.workspace("demo")
        let before = try await send(.status, to: daemon)

        let a = try await workspace.existing("a")
        let z = try await workspace.existing("z")
        var scans = 0
        let rows = try await workspace.publications.read {
            scans += 1
            let first = await a.status
            if scans == 1 { try #require(await daemon.handle(up).code == 0) }
            return [first, await z.status]
        }
        let after = try await send(.status, to: daemon)
        let crossing = Reports.status(rows)
        try #require(scans == 2)
        try #require(before.stdout != after.stdout)
        try #require(crossing.stdout == after.stdout, "\(crossing.stdout)")
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func pendingGroupIncludesMembersWhoseLaunchHasNotStarted() async throws {
        let trial = try Evidence.Trial(["boundary/executed/publication/complete staging group"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let specs = ["a": fixture.offline, "z": fixture.offline, "resident": fixture.offline]
        try await send(.project(.up, specs, []), to: daemon)
        try await send(.project(.stop, nil, ["a", "z"]), to: daemon)
        let z = try await daemon.workspace("demo").existing("z")
        let files = try ContainerFiles(home: home, project: "demo", service: "z")
        for name in ["stdout.log", "stderr.log"] {
            try Data().write(to: files.directory.appendingPathComponent(name))
        }

        await runtime.pauseNextLaunch()
        let group = Task { await daemon.handle(fixture.request(.project(.up, specs, []))) }
        try await runtime.waitForLaunch()
        let response = await daemon.handle(fixture.request(.status))
        let readable = try? await z.openLogs()
        await runtime.resumeLaunch()
        try #require(await group.value.code == 0)
        try #require(response.stdout.contains("a\tstarting\t-"))
        try #require(response.stdout.contains("z\tstarting\t-"))
        try #require(response.stdout.contains("resident\trunning\t-"))
        try #require(readable == nil)
        _ = try await z.openLogs()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


private struct KnownDevices: HostDevices {
    func device(gateway: String, mac: String) -> String? { "bridge42" }
}

extension LifecycleRegressionTests {
    @Test func interfaceLookupIncludesEarlierAbsences() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/interfaceRead"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let specs = ["a": fixture.connected, "b": fixture.connected]
        try await send(.project(.up, specs, []), to: daemon)
        try await send(.project(.stop, nil, ["a"]), to: daemon)
        let members = await daemon.workspace("demo").targets([]).map(InterfaceSource.init)
        let known: HostLookup = { _ in KnownDevices() }

        let original = try await Reports.interfaces(members, lookup: known, network: nil, quiet: true)
        try #require(original.stdout == "bridge42\n")
        let request = fixture.request(.project(.start, nil, ["a"]))
        let changing: HostLookup = { _ in
            let result = await daemon.handle(request)
            #expect(result.code == 0)
            return KnownDevices()
        }
        let failure = try await #require(throws: Problem.self) {
            _ = try await Reports.interfaces(members, lookup: changing, network: nil, quiet: true)
        }
        try #require(failure.description.contains("Interfaces changed"))
        try await #require(throws: Problem.self) {
            _ = try await Reports.interfaces(members, lookup: known, network: nil, quiet: true)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func stoppedExitKeepsItsLogsAcrossWriteRetry(interrupted: Bool) async throws {
        let mode = interrupted ? "retried" : "saved"
        let trial = try Evidence.Trial(["boundary/executed/execution/stoppedExit/\(mode)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let peer = RetryPublication()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let spec = Spec(
            image: fixture.image,
            command: ["run"],
            restart: .onFailure(2),
            networks: fixture.connected.networks
        )
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let member = try await daemon.workspace("demo").existing("app")
        let first = try #require(await runtime.current)
        await first.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        clock.advance(by: .milliseconds(100))
        try await waitFor("second publication") { await peer.waiting }

        let guest = try #require(await runtime.current)
        let folder = try app.directory
        try Data("saved".utf8).write(to: folder.appendingPathComponent("stdout.log"))
        try Data().write(to: folder.appendingPathComponent("stderr.log"))
        await guest.rejectStop(true)
        await guest.exit(7)
        do {
            try await waitFor("observed exit") { await member.obligations.contains(.retireExited) }
        } catch {
            await peer.release()
            throw error
        }
        await peer.release()
        try await waitFor("unconfirmed stop") { await member.state == .failed }

        let fault = interrupted ? try WriteInterruption(exitIn: home, service: "app", timing: .before) : nil
        await guest.rejectStop(false)
        let response = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        if let fault {
            try #require(response.code != 0 && fault.observed(response.stderr))
            try fault.remove()
        } else {
            try #require(response.code == 0)
        }

        let id = try #require(try app.load()?.id)
        for _ in 0..<5 {
            clock.advance(by: .seconds(1))
            _ = await daemon.review(.container(fixture.owner, id))
        }
        try await waitFor("stopped exit written") {
            try await member.state == .stopped && app.restartHistory(id).lastExit?.code == 7
        }
        let (_, out, err) = try await member.openLogs()
        defer {
            try? out.close()
            try? err.close()
        }
        try #require(try out.readToEnd() == Data("saved".utf8))
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
