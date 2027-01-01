import Darwin
import Domain
import Foundation
import LocalAPI
import Synchronization
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test(arguments: [Action.start, .restart], [false, true])
    func completedServiceReleasesItsOwnClaim(_ action: Action, vacantPeer: Bool) async throws {
        try await checkIndependentClaims(action, vacantPeer: vacantPeer, traffic: false)
    }

    @Test func independentPublicationDuringMetadataTraffic() async throws {
        try await checkIndependentClaims(.start, vacantPeer: false, traffic: true)
    }

    private func checkIndependentClaims(_ action: Action, vacantPeer: Bool, traffic: Bool) async throws {
        let situation = traffic ? "competing" : (vacantPeer ? "vacantPeer" : "detached")
        let trial = try Evidence.Trial(["boundary/executed/admission/\(situation)/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        if vacantPeer {
            let plan = ProjectSpec(
                name: "demo",
                services: ["a": fixture.offline, "b": fixture.offline, "c": fixture.offline]
            )
            try await send(.up(plan, selected: ["a", "b"], build: false), to: daemon)
        } else {
            _ = try await project.run(.up, specs: ["a": fixture.offline, "b": fixture.offline], selected: [])
        }
        if action == .start { _ = try await project.run(.stop, selected: []) }

        if traffic {
            try await MetadataTraffic.during(in: home) {
                try await publishIndependentPeer(action, daemon: daemon, runtime: runtime)
            }
        } else {
            try await publishIndependentPeer(action, daemon: daemon, runtime: runtime)
        }
        try #require(await project.status().filter { $0.state == .running }.count == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    private func publishIndependentPeer(_ action: Action, daemon: Daemon, runtime: FakeRuntime) async throws {
        await runtime.pauseNextLaunch()
        let running = Task { await daemon.handle(fixture.request(.project(action, nil, []))) }
        do {
            try await runtime.waitForLaunch()
            try await waitFor("independent service published") {
                let gates = await runtime.gates
                return gates.count == 4 && gates[3].isPublished
            }
            let owner = try #require(await runtime.launchOwners.last)
            let guest = try #require(await runtime.guests[owner])
            let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, [owner.service]))) }
            try await waitFor("independent service stopped") { await guest.code == 0 }
            let reply = await stop.value
            try #require(reply.code == 0, "\(reply.stderr)")
            try #require(await !runtime.pausedLaunchWasCancelled)
        } catch {
            await runtime.resumeLaunch()
            _ = await running.value
            throw error
        }
        await runtime.resumeLaunch()
        let response = await running.value
        try #require(response.code == 0, "\(response.stderr)")
    }

    @Test(arguments: [Action.start, .up])
    func unrelatedStopCannotCancelFullSelection(_ action: Action) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/vacant/\(action.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        let specs = ["app": fixture.offline]
        if action == .start {
            _ = try await project.run(.up, specs: specs, selected: [])
            _ = try await project.run(.stop, selected: [])
        }
        await runtime.pauseNextLaunch()
        let command = fixture.request(.project(action, action == .up ? specs : nil, []))
        let launch = Task { await daemon.handle(command) }
        try await runtime.waitForLaunch()
        let completed = Mutex(false)
        let stop = Task {
            let response = await daemon.handle(fixture.request(.project(.stop, nil, ["unknown"])))
            completed.withLock { $0 = true }
            return response
        }
        do {
            try await waitFor("stop observed while launch is paused") {
                if await daemon.waitingOperations.count >= 2 { return true }
                return action == .start && completed.withLock { $0 }
            }
            if action == .up { try #require(!completed.withLock { $0 }) }
            try #require(await !runtime.pausedLaunchWasCancelled)
        } catch {
            await runtime.resumeLaunch()
            _ = await launch.value
            _ = await stop.value
            throw error
        }
        await runtime.resumeLaunch()
        let output = await launch.value
        let stopped = await stop.value
        try #require(output.code == 0, "\(output.stderr)")
        try #require(stopped.code == 0, "\(stopped.stderr)")

        let store = LocalStorage(home: home)
        let launchID = try #require(output.operationID)
        let stopID = try #require(stopped.operationID)
        try #require(launchID != stopID)
        try #require(try store.result(launchID)?.outcomes == ["app": .achieved])
        try #require(try store.result(stopID)?.outcomes == ["unknown": .achieved])
        try #require(try await project.existing("app").state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func stoppingOneServicePreservesOtherDiskWait() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/partialStart"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": fixture.offline, "b": fixture.offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        let other = try ContainerFiles(home: home, project: "demo", service: "b")
        let disk = try FileHandle(forUpdating: other.directory.appendingPathComponent("rootfs.ext4"))
        defer { try? disk.close() }
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        let locked = fcntl(disk.fileDescriptor, F_OFD_SETLK, &lock)
        try #require(locked == 0)
        await runtime.pauseNextLaunch()
        let launch = Task { await daemon.handle(fixture.request(.project(.start, nil, ["app", "b"]))) }
        try await runtime.waitForLaunch()
        try await clock.waitForAlarm(in: .milliseconds(50))
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        do {
            try await waitFor("stop committed") { try !app.interruptedStops().isEmpty }
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        try disk.close()
        clock.advance(by: .milliseconds(50))
        await runtime.resumeLaunch()
        let output = await launch.value
        try #require(await stop.value.code == 0)
        let id = try #require(output.operationID)
        let result = try #require(try LocalStorage(home: home).result(id))
        try #require(result.outcomes == ["app": .superseded, "b": .achieved])
        try #require(try await project.existing("b").state == .running)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func coldClassificationOpensHealthyOwners(siblings: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/classification/\(siblings)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let prior = try await fixture.setup(FakeRuntime())
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        if siblings {
            _ = try await prior.workspace("demo").run(.up, specs: ["a": spec, "b": spec], selected: [])
        } else {
            for name in ["a", "b"] {
                _ = try await prior.workspace(name).run(.up, specs: ["app": spec], selected: [])
            }
        }
        try await prior.shutdown()

        let runtime = FakeRuntime()
        await runtime.pauseNextLaunch()
        let next = Daemon(home: home, runtime: runtime, catalog: await prior.catalog)
        let inventory = try StartupCleanup.run(in: home)
        let boot = Task { try await next.restore(inventory) }
        do {
            try await runtime.waitForLaunch()
            try await waitFor("independent restoration") {
                let gates = await runtime.gates
                return gates.count == 2 && gates[1].isPublished
            }
            let other = try #require(await runtime.launchOwners.last)
            let status = await next.handle(Request(project: other.project, service: "", command: .status))
            try #require(status.code == 0 && status.stdout.contains("\(other.service)\trunning"))
            let guest = try #require(await runtime.guests[other])
            let stop = Request(
                project: other.project,
                service: "",
                command: .project(.stop, nil, [other.service])
            )
            let reply = Task { await next.handle(stop) }
            try await waitFor("stop during restoration") { await guest.code == 0 }
            try #require(await reply.value.code == 0)
        } catch {
            await runtime.resumeLaunch()
            _ = try? await boot.value
            throw error
        }
        await runtime.resumeLaunch()
        try await boot.value
        try await next.shutdown()
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test(arguments: [[], ["app", "peer"], ["app", "peer", "vacant"]])
    func stopGroupWaitsOnlyForConflictingMembers(names: [String]) async throws {
        let scenario = names.contains("vacant") ? "vacant" : String(names.isEmpty)
        let trial = try Evidence.Trial(["boundary/executed/admission/groupStop/\(scenario)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(
            .up,
            specs: ["app": fixture.offline, "peer": fixture.offline],
            selected: []
        )
        let other = Owner(project: "demo", service: "peer")
        let guest = try #require(await runtime.guests[other])
        await runtime.pauseNextLaunch()
        let launch = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, names))) }
        let id: UUID
        do {
            try await waitFor("independent owner stopped") { await guest.code == 0 }
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(31))
            let result = await stop.value
            try #require(result.code == 2)
            id = try #require(result.operationID)
            let db = Database(home: home)
            try await waitFor("peer receipt before releasing the interrupted VM") {
                try db.read { rows in
                    try rows.select(
                        "SELECT service FROM request_members WHERE request=? AND service='peer' AND outcome='achieved'",
                        [id.uuidString]
                    ) == [["peer"]]
                }
            }
            try #require(try await workspace.existing("peer").state == .stopped)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        _ = await launch.value
        try await waitFor("both stops confirmed") {
            guard let outcomes = try LocalStorage(home: home).result(id)?.outcomes else { return false }
            return Set(outcomes.keys) == Set(names.isEmpty ? ["app", "peer"] : names)
                && outcomes.values.allSatisfy { $0 == .achieved }
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func retryReleasesPublishedOwnersWhilePeerIsSuspended(siblings: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/retryRelease/\(siblings)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = RestorationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let prior = try await fixture.setup(runtime)
        for name in ["alpha", "beta"] {
            let network = NetworkConfig(name: name, subnet: name == "alpha" ? "10.72.0.0/24" : "10.74.0.0/24")
            let spec = Spec(
                image: fixture.image,
                command: ["run"],
                restart: .always,
                networks: [Attachment(network)]
            )
            let project = await prior.workspace(siblings ? "demo" : name)
            _ = try await project.single(name, action: .up, spec: spec)
        }
        try await prior.shutdown()

        let clock = ManualClock()
        let next = Daemon(home: home, runtime: runtime, catalog: await prior.catalog, clock: clock)
        await peer.block(.busy)
        try await next.restore(StartupCleanup.run(in: home))
        try await clock.waitForAlarm(in: .seconds(90))
        await peer.block(nil)
        await runtime.pauseNextLaunch()
        clock.advance(by: .seconds(90))
        try await runtime.waitForLaunch()

        do {
            try await waitFor("independent retry published") {
                let gates = await runtime.gates
                return gates.count == 4 && gates[3].isPublished
            }
            let owners = await runtime.launchOwners
            let live = owners[3]
            try await waitFor("published lease released before unrelated response") {
                await !next.isBusy(.observing(live))
            }
            try #require(await next.isBusy(.observing(owners[2])))
            try #require(await next.hostRetries.entries[live] == nil)
            let command = Request(
                project: live.project,
                service: "",
                command: .project(.restart, nil, [live.service])
            )
            let restart = Task { await next.handle(command) }
            try await waitFor("restarted independent target") { await runtime.launchRequests == 5 }
            try #require(await restart.value.code == 0)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        try await next.waitForHostIdle()
        try #require(await next.homeAvailable)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func staleBatchCannotReleaseReacquiredOwner() throws {
        let trial = try Evidence.Trial(["boundary/constructed/admission/grantGeneration"])
        var admission = Admission()
        let owner = fixture.owner
        let peer = Owner(project: owner.project, service: "peer")
        let resources = [Resource.observing(owner), .observing(peer)]
        let granted = admission.claim(resources, action: .restart)
        try #require(granted)
        let group = try admission.grant(for: resources)
        admission.finish(group, owners: [owner])
        let renewed = admission.claim([resources[0]], action: .start)
        try #require(renewed)
        admission.finish(group)
        try #require(admission.contains(resources[0]))
        try #require(!admission.contains(resources[1]))
        admission.release([resources[0]])
        try #require(admission.idle)
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func failedInterruptStillStopsIndependentLiveOwner() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/failedInterrupt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let workspace = await daemon.workspace("demo")
        _ = try await workspace.run(
            .up,
            specs: ["app": fixture.offline, "peer": fixture.offline],
            selected: []
        )
        let other = Owner(project: "demo", service: "peer")
        let guest = try #require(await runtime.guests[other])
        let peer = try await workspace.existing("peer")
        let id = try #require(await peer.containerID)
        await runtime.pauseNextLaunch()
        let launch = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let fault = try WriteInterruption(restartHistoryIn: home, service: "peer")
        let stop = Task { await daemon.handle(fixture.request(.project(.stop, nil, []))) }
        do {
            try await waitFor("live stop without a durable group") { await guest.code == 0 }
            try #require(await peer.obligations.contains(.saveStop))
            try await clock.waitForAlarm(in: .seconds(30))
            clock.advance(by: .seconds(31))
            let reply = await stop.value
            try #require(reply.code == 2 && reply.operationID == nil)
            try #require(reply.stderr.contains("registration pending"))
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        try fault.remove()
        await runtime.resumeLaunch()
        _ = await launch.value
        try await waitFor("stop persisted on the original disk") {
            _ = await daemon.review(.container(other, id))
            let files = try ContainerFiles(home: home, project: "demo", service: "peer")
            return try files.load()?.manuallyStopped == true
        }
        try #require(await peer.containerID == id)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func disconnectStopsPeerBeforeReplacementReply() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/attachedPeer"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let plan = ProjectSpec(name: "demo", services: ["app": fixture.offline, "peer": fixture.offline])
        let (output, logs) = await daemon.foregroundLaunch(
            fixture.request(.foregroundUp(plan, selected: [], build: false))
        )
        let selection = try #require(logs)
        let ids = try #require(output.identities)
        let peer = Owner(project: "demo", service: "peer")
        let guest = try #require(await runtime.guests[peer])
        await runtime.pauseNextLaunch()
        let launch = Task { await daemon.handle(fixture.request(.project(.restart, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let stop = Task { try await daemon.stopAttached(selection, identities: ids) }
        do {
            try await waitFor("independent attached VM stopped") { await guest.code == 0 }
            try await waitFor("independent slot released") { await !daemon.isBusy(.observing(peer)) }
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        _ = await launch.value
        try await stop.value
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func disconnectDoesNotWaitForAnIndependentStop() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/overlappingStops"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let plan = ProjectSpec(name: "demo", services: ["app": fixture.offline, "peer": fixture.offline])
        let (result, logs) = await daemon.foregroundLaunch(
            fixture.request(.foregroundUp(plan, selected: [], build: false))
        )
        let selection = try #require(logs)
        let identities = try #require(result.identities)
        let peer = Owner(project: "demo", service: "peer")
        let app = try #require(await runtime.guests[fixture.owner])
        let sibling = try #require(await runtime.guests[peer])
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        await app.pauseBeforeStop {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let first = Task { await daemon.handle(fixture.request(.project(.stop, nil, ["app"]))) }
        for await _ in entered.stream {}
        let disconnect = Task { try await daemon.stopAttached(selection, identities: identities) }
        do {
            defer { resume.continuation.finish() }
            try await waitFor("unrelated foreground owner") { await sibling.code == 0 }
            try await waitFor("independent stop released") { await !daemon.isBusy(.observing(peer)) }
            try #require(await app.code == nil)
            try #require(await daemon.isBusy(.observing(fixture.owner)))
        }
        _ = await first.value
        try await disconnect.value
        try #require(await app.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func independentConfirmationSurvivesPeerWait() async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/localDecision"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await fixture.setup(runtime, clock: clock)
        let files = try app
        try await send(.project(.up, ["app": fixture.offline, "b": fixture.offline], []), to: daemon)
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER fail_publication BEFORE UPDATE OF published ON operation_participants
                BEGIN SELECT RAISE(ABORT,'publication fault'); END
                """
            )
        }
        await runtime.pauseNextLaunch()
        let group = Task { await daemon.handle(fixture.request(.project(.restart, nil, []))) }
        try await runtime.waitForLaunch()
        do {
            try await waitFor("committed independent restart") {
                guard await runtime.gates.count == 4, let owner = await runtime.launchOwners.last else {
                    return false
                }
                return await !daemon.isBusy(.observing(owner))
            }
            let pending = try files.pendingOperations()
            try #require(pending.count == 2 && pending.filter(\.committed).count == 1)
            try #require(await !runtime.gates[3].isPublished)
            try files.db.update { try $0.execute("DROP TRIGGER fail_publication") }
            try await clock.waitForAlarm(in: .seconds(1))
            clock.advance(by: .seconds(1))
            try await waitFor("publication retry before peer reply") { await runtime.gates[3].isPublished }
            try #require(await runtime.launchRequests == 4)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        try #require(await group.value.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
