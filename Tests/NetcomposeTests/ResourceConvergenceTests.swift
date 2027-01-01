import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import Synchronization
import TestModel
import Testing

@testable import Application
@_spi(RecoveryAdmission) @_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test func resourceContractRediscoverWithdrawal() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/rediscoverWithdrawal"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let files = try app
        let store = LocalStorage(home: home)
        let input = try #require(
            RecoveryScenario.required.first {
                $0.primary.effect == .abortIntent && $0.primary.timing == .after
            }
        )
        let failure = try #require(try DatabaseFault(in: home, fault: input.primary))
        await peer.interrupt(.lostPrepare)
        let request = fixture.request(.project(.up, ["app": fixture.connected], []))
        let result = await daemon.handle(request)
        try failure.remove()
        await peer.interrupt(nil)
        try #require(failure.observed(result.stderr))
        let id = try #require(result.operationID)
        let tx = try #require(try files.pendingOperation()?.change.id)
        try #require(try files.candidate(tx).decision == .withdrawing)
        try #require(try files.pendingAbort() == nil)
        try #require(try store.result(id)?.outcomes["app"] == .pending)
        try #require(try await peer.perform(.inspect).transactions[tx] == "demo")

        await daemon.dropConfirmation(tx)
        let key = ReconciliationTarget.transaction("demo", tx)
        let inventory = await daemon.discoverWork(.durable)
        try #require(inventory.contains(key))
        let deadline = try #require(await daemon.review(key))
        clock.advance(by: clock.now.duration(to: deadline))
        _ = await daemon.review(key)
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.pendingAbort() == nil)
        try #require(try !store.unfinishedRequests().contains(id))
        try #require(try await peer.perform(.inspect).transactions.isEmpty)
        try #require(await runtime.launchRequests == 0)

        // A later open candidate in the same project retains its own writer.
        await runtime.pauseNextLaunch()
        let next = Task { await daemon.handle(request) }
        do {
            try await runtime.waitForLaunch()
            let active = try #require(try files.pendingOperation()?.change.id)
            let snapshot = try store.admissionSnapshot(project: "demo")
            try #require(
                !snapshot.decisionsToReview(inherited: nil, activeRequests: await daemon.submittedProjects)
                    .contains(active)
            )
            _ = await daemon.review(key)
            try #require(try files.candidate(active).decision == .open)
        } catch {
            await runtime.resumeLaunch()
            _ = await next.value
            throw error
        }
        await runtime.resumeLaunch()
        try #require(await next.value.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func resourceContractFollowAfterDown(unread: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/followAfterDown/\(unread)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let logs = try app.directory
        try Data().write(to: logs.appendingPathComponent("stdout.log"))
        try Data().write(to: logs.appendingPathComponent("stderr.log"))
        let selection = try await daemon.logSelection(
            for: fixture.request(.logs(["app"], follow: true, attached: false))
        )
        let session = try await LogSession(selection)
        let io = SessionIO { _, _ in }
        if unread { try Data("final".utf8).write(to: logs.appendingPathComponent("stdout.log")) }
        try await send(.project(.down, nil, []), to: daemon)
        let done = Mutex(false)
        let follow = Task {
            _ = try await session.send(to: io, follow: true)
            done.withLock { $0 = true }
        }
        defer { io.disconnect() }
        try await waitFor("log completion") { done.withLock { $0 } }
        let finished = done.withLock { $0 }

        try #require(finished)
        io.disconnect()
        _ = try await follow.value
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [1, 2])
    func resourceContractWithdrawalAfterDelete(_ cuts: Int) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/withdrawalAfterDelete/\(cuts)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try app
        let runtime = FakeRuntime()
        let tx = try files.reserveFixtureDisk()
        let boot = await runtime.resolve(fixture.offline)
        let created = try await files.prepareDisk(boot, transaction: tx, using: runtime)
        let intent = try #require(try files.db.read { try $0.get(files.index) })
        var retirement = try RetirementOperation(files, intent: intent, expected: created.take())
        for _ in 0..<cuts { _ = try retirement.advance() }
        let daemon = try await fixture.setup(FakeRuntime(), clock: ManualClock())
        let repair = await daemon.reconcile(.project("demo"))
        let down = await daemon.handle(fixture.request(.project(.down, nil, [])))
        let active = try files.pendingOperation()?.change.id
        try #require(repair.code == 0)
        try #require(down.code == 0)
        try #require(active == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceContractMigratingForeignKey() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/migratingForeignKey"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let files = try app
        var ids = [String: TransactionID]()
        for name in ["a", "z"] {
            let owner = Owner(project: name, service: "app")
            await peer.interrupt(.up, owner: owner)
            let workspace = await daemon.workspace(name)
            let spec = Spec(
                image: fixture.image,
                command: ["run"],
                networks: [
                    Attachment(
                        NetworkConfig(name: "lan", subnet: name == "a" ? "10.99.82.0/24" : "10.99.83.0/24")
                    )
                ]
            )
            do {
                _ = try await workspace.run(.up, specs: ["app": spec], selected: [])
            } catch is RecoveryPending {}
            let file = try ContainerFiles(home: home, project: name, service: "app")
            let operation = try #require(try file.pendingOperation())
            try #require(operation.committed)
            ids[name] = operation.change.id
        }
        await daemon.beginShutdown()
        let a = try ContainerFiles(home: home, project: "a", service: "app")
        let z = try ContainerFiles(home: home, project: "z", service: "app")
        let good = try #require(try z.pendingOperation()?.launchAttempts?["app"])
        try files.db.update { rows in
            let bytes = try #require(try rows.data(a.operation))
            var data = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var change = try #require(data["change"] as? [String: Any])
            change["id"] = ids["z"]!.rawValue.uuidString
            data["change"] = change
            try rows.write(a.operation, JSONSerialization.data(withJSONObject: data))
            try #require(throws: Problem.self) { try a.pendingOperations(in: rows) }
        }
        let actual = try files.db.read {
            try $0.select(
                "SELECT attempt FROM operation_participants WHERE operation_id=?",
                [ids["z"]!.description]
            )
        }

        try #require(actual == [[good.uuidString]])
        let next = Daemon(
            home: home,
            runtime: FakeRuntime(),
            catalog: await daemon.catalog,
            clock: ManualClock()
        )
        try await next.restore(StartupCleanup.run(in: home))

        try #require(await next.isolated["z"] == nil)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test(arguments: [false, true])
    func resourceContractStaleRunningDependency(stop: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/staleRunningDependency",
            "boundary/executed/convergence/launchWaitDeadline",
            "boundary/executed/convergence/resumeRestart/stop=\(stop)",
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let worker = Spec(
            image: fixture.image,
            command: ["run"],
            networks: fixture.connected.networks,
            dependsOn: ["db"]
        )
        let leaf = Spec(image: fixture.image, command: ["run"], dependsOn: ["z"])
        let specs = ["a": fixture.offline, "db": fixture.offline, "z": worker, "zz": leaf]
        try await send(.project(.up, specs, []), to: daemon)
        let db = try #require(await runtime.guests[Owner(project: "demo", service: "db")])
        let database = try await daemon.workspace("demo").existing("db")
        let consumer = try await daemon.workspace("demo").existing("z")
        let dependent = try await daemon.workspace("demo").existing("zz")
        let dependentID = try #require(await dependent.containerID)
        let store = LocalStorage(home: home)
        let disk = try #require(await consumer.containerID)
        let original = try #require(await database.containerID)
        let reader = LogSource(controller: consumer)
        let prior = try #require(await runtime.guests[consumer.owner])
        let permitStop = AsyncStream<Void>.makeStream()
        defer { permitStop.continuation.finish() }
        await prior.pauseBeforeStop { for await _ in permitStop.stream {} }
        await runtime.pauseNextLaunch()
        let restart = Task {
            await daemon.handle(fixture.request(.project(.restart, nil, ["a", "z", "zz"])))
        }
        do {
            try await runtime.waitForLaunch()
            try #require(await runtime.launchOwners.last?.service == "a")
            await db.exit(0)
            try await waitFor("database exit observed before dispatch of z") {
                await database.state == .exited
            }
            try #require(await runtime.launchRequests == 5)
            permitStop.continuation.finish()
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        await runtime.resumeLaunch()
        let result = await restart.value
        let launched = await runtime.launchOwners.map(\.service)
        let state = await consumer.state

        try #require(result.code == 2, "\(result.stderr)")
        let initial = launched.prefix(4)
        try #require(initial.sorted() == ["a", "db", "z", "zz"])
        try #require(initial.filter { $0 != "a" } == ["db", "z", "zz"])
        try #require(Array(launched.dropFirst(4)) == ["a"])
        try #require(state != .running)
        let id = try #require(result.operationID)
        try #require(try store.result(id)?.outcomes == ["a": .achieved, "z": .pending, "zz": .pending])
        try #require(try store.pendingRequest(id)?.targets["z"] == disk)
        let wait = try #require(await daemon.hostRetries.entries[consumer.owner])
        try #require(wait.attempt.target == disk)
        try #require(wait.attempt.dependencyTargets == ["db": original])
        try #require(wait.waitingFor == [database.owner])
        let child = try #require(await daemon.hostRetries.entries[dependent.owner])
        try #require(child.attempt.target == dependentID)
        try #require(child.attempt.dependencyTargets == ["z": disk])
        try #require(child.waitingFor == [consumer.owner])
        let expiry = clock.now + .seconds(30)
        let held = try #require(await consumer.launchWait)
        try #require(held.target == disk && held.dependencies == ["db": original])
        try #require(held.triggers == [.dependencies: .running(["db": original])])
        try #require(await consumer.nextDeadline == expiry)
        try #require(await dependent.launchWaitDeadline(for: dependentID) == expiry)
        try #require(await consumer.launchWaitDeadline(for: dependentID) == nil)
        clock.advance(by: .seconds(30))
        _ = await daemon.review(.container(consumer.owner, disk))
        _ = await daemon.review(.container(dependent.owner, dependentID))
        try #require(await consumer.launchWaitDeadline(for: disk) == nil)
        try #require(await consumer.launchWait?.triggers == held.triggers)
        try #require(await runtime.launchRequests == 5)
        try #require(try store.result(id)?.outcomes["z"] == .pending)
        try #require(try await !LogSource.canFinishFollowing([reader]))
        try #require(try await !LogSource.canFinishFollowing([LogSource(controller: dependent)]))
        try #require(try await runtime.networks.perform(.inspect).leases[consumer.owner] == nil)
        try #require(try consumer.networkStore.heldAllocation(disk) == nil)
        if stop {
            try await send(.project(.stop, nil, ["z", "zz"]), to: daemon)
            try #require(try await LogSource.canFinishFollowing([reader]))
        }
        try await send(.project(.start, nil, ["db"]), to: daemon)
        _ = await daemon.review(.home)
        if !stop {
            try await waitFor("first dependency published") { await consumer.state == .running }
        }
        _ = await daemon.review(.container(consumer.owner, disk))
        _ = await daemon.review(.home)
        if !stop {
            try await waitFor("dependent published and acknowledged") {
                let complete = await daemon.hostRetries.entries[dependent.owner] == nil
                return try complete && store.result(id)?.outcomes["zz"] == .achieved
            }
        }
        _ = await daemon.review(.home)
        try #require(await consumer.containerID == disk)
        try #require(await dependent.containerID == dependentID)
        try #require(await database.containerID == original)
        try #require(await consumer.state == (stop ? .stopped : .running))
        try #require(await consumer.launchWait == nil)
        try #require(await dependent.launchWait == nil)
        try #require(try await consumer.pendingRestart() == nil)
        try #require(try await dependent.pendingRestart() == nil)
        try #require(await dependent.state == (stop ? .stopped : .running))
        let resumed = await runtime.launchOwners.dropFirst(5).map(\.service)
        try #require(resumed == (stop ? ["db"] : ["db", "z", "zz"]))
        try #require(await daemon.hostRetries.entries[consumer.owner] == nil)
        try #require(await daemon.hostRetries.entries[dependent.owner] == nil)
        let finished = try #require(try store.result(id))
        let expected: OperationResult.Outcome = stop ? .superseded : .achieved
        try #require(finished.outcomes == ["a": .achieved, "z": expected, "zz": expected])
        try #require(finished.code == (stop ? 1 : 0))
        try #require(try !store.unfinishedRequests().contains(id))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
extension RecoveryContractTests {
    @Test(arguments: [false, true])
    func resourceContractDelayedWithdrawal(_ automatic: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/delayedWithdrawal/\(automatic)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let spec = connected
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, spec = spec as Spec] in
            let network = ProjectCrashPeer(location.appendingPathComponent("cut"))
            let runtime = FakeRuntime(networkService: network)
            let project = Workspace(
                project: "demo",
                home: location,
                runtime: runtime,
                launches: LaunchScope()
            )
            await network.arm(.preparing)
            _ = try await project.run(.up, specs: ["app": spec, "peer": spec], selected: [])

            throw Problem("Did not reach the requested interruption")
        }

        let witness = try String(contentsOf: location.appendingPathComponent("cut"), encoding: .utf8)
        try #require(witness == ProjectCrashCut.preparing.rawValue)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let operation = try #require(try files.pendingOperation())
        try #require(!operation.committed)
        let created = try #require(operation.creating)
        try #require(Set(created.keys) == ["app", "peer"])
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        await network.interrupt(automatic ? .reset : .offline)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        await network.interrupt(nil)
        let command = request(.project(.up, ["app": spec, "peer": spec], []))
        let delays = [1, 3, 10, 300, 300]
        for delay in delays {
            let keys = await daemon.discoverWork(.durable)
            for target in keys { _ = await daemon.review(target) }
            clock.advance(by: .seconds(delay))
        }
        try #require(try files.pendingOperations().isEmpty)
        try #require(try files.load() == nil)
        let result = await daemon.handle(command)
        try #require(result.code == 0, "\(result.stderr)")
        try #require(try files.load()?.id != operation.creating?["app"])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test func resourceContractUnpublishedDependency() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/unpublishedDependency"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let worker = Spec(image: fixture.image, command: ["run"], dependsOn: ["db"])
        let specs = ["db": fixture.connected, "app": worker]
        try await send(.project(.up, specs, []), to: daemon)
        let db = try await daemon.workspace("demo").existing("db")
        let prior = try #require(await runtime.guests[fixture.owner])
        await peer.interrupt(.restart, owner: db.owner)
        let interrupted = await daemon.handle(fixture.request(.project(.restart, nil, ["db"])))
        try #require(interrupted.code == 2)
        try #require(await db.state == .starting)
        try #require(await runtime.launchRequests == 3)
        let result = await daemon.handle(fixture.request(.project(.restart, nil, ["app"])))
        let launched = await runtime.launchOwners.map(\.service)
        try #require(await db.state == .starting)

        try #require(result.code != 0)
        try #require(launched == ["db", "app", "db"])
        try #require(await prior.code == nil)
        try await peer.restore(#require(await peer.removed))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
private actor TransientCommitPeer: NetworkService {
    private let network = FakeRuntime().networks
    private var refuse = true
    private(set) var commits = 0
    func allow() { refuse = false }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .commit = command {
            commits += 1
            if refuse { throw Problem("Commit temporarily unavailable") }
        }
        return try await network.perform(command)
    }
}

extension LifecycleRegressionTests {
    private struct ExhaustedCommit {
        let peer: TransientCommitPeer
        let runtime: FakeRuntime
        let clock: ManualClock
        let daemon: Daemon
        let global: TransactionID
        let upID: UUID
    }

    private func prepareExhaustedCommit() async throws -> ExhaustedCommit {
        let peer = TransientCommitPeer()
        let clock = ManualClock(deliverAlarms: false)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        let files = try app
        try await send(.project(.up, ["worker": fixture.offline], []), to: daemon)
        try await send(.project(.stop, nil, ["worker"]), to: daemon)
        let up = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], ["app"])))
        try #require(up.code == 2, "\(up.stderr)")
        let upID = try #require(up.operationID)
        let global = try #require(try files.pendingOperation()?.change.id)
        let identity = try #require(try files.projectIdentity())
        let target = ReconciliationTarget.project("demo", identity)
        for delay in [1, 3, 10] {
            clock.advance(by: .seconds(delay))
            _ = await daemon.review(target)
        }
        try #require(try files.pendingOperation()?.canRetryConfirmation == false)
        try #require(await peer.commits == 4)
        return ExhaustedCommit(
            peer: peer,
            runtime: runtime,
            clock: clock,
            daemon: daemon,
            global: global,
            upID: upID
        )
    }

    private func checkColdSettlement(_ setup: ExhaustedCommit, workerRequest: UUID) async throws {
        await setup.daemon.beginShutdown()
        let runtime = FakeRuntime(networkService: setup.peer)
        let next = Daemon(
            home: home,
            runtime: runtime,
            catalog: await setup.daemon.catalog,
            clock: setup.clock
        )
        try await next.restore(StartupCleanup.run(in: home))

        let store = LocalStorage(home: home)
        for phase in 0...1 {
            if phase == 1 {
                setup.clock.advance(by: .seconds(60))
                for key in await next.discoverWork(.durable) { _ = await next.review(key) }
            }
            try #require(try app.pendingOperations().map(\.change.id) == [setup.global])
            try #require(try store.result(workerRequest)?.outcomes == ["worker": .failed])
            try #require(try store.result(setup.upID)?.outcomes == ["app": .pending])
            try #require(try await setup.peer.perform(.inspect).transactions[setup.global] == "demo")
            try #require(await setup.peer.commits == 4)
            try #require(await runtime.launchRequests == 0)
        }
        await next.beginShutdown()
    }

    @Test(arguments: [false, true])
    func localWithdrawalWithExhaustedCommit(cold: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/localWithdrawalWithExhaustedCommit" + (cold ? "/cold" : "")
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let setup = try await prepareExhaustedCommit()
        let files = try app
        let store = LocalStorage(home: home)
        let (peer, daemon, runtime) = (setup.peer, setup.daemon, setup.runtime)
        let (global, upID, clock) = (setup.global, setup.upID, setup.clock)

        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER block_worker BEFORE UPDATE OF resource_revision ON operations
                WHEN OLD.resource_revision=0 BEGIN SELECT RAISE(ABORT,'worker observation lost'); END;
                CREATE TRIGGER block_decision BEFORE UPDATE OF withdrawing ON operations
                BEGIN SELECT RAISE(ABORT,'withdrawal lost'); END;
                """
            )
        }
        let start = fixture.request(.project(.start, nil, ["worker"]))
        let first = await daemon.handle(start)
        try #require(first.code != 0)
        let id = try #require(first.operationID)
        let local = try #require(try files.pendingOperations().first { $0.localTargets?["worker"] != nil })
        try #require(try files.candidate(local.change.id).decision == .open)
        try files.db.update { try $0.execute("DROP TRIGGER block_worker; DROP TRIGGER block_decision") }

        if cold {
            try await checkColdSettlement(setup, workerRequest: id)
            try trial.finish(.passed)
            return
        }

        await daemon.dropConfirmation(local.change.id)
        let key = ReconciliationTarget.transaction("demo", local.change.id)
        try #require(await daemon.discoverWork(.durable).contains(key))
        _ = await daemon.review(key)
        clock.advance(by: .seconds(1))
        _ = await daemon.review(key)
        for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        try #require(try files.pendingOperations().map(\.change.id) == [global])
        try #require(try store.result(id)?.outcomes == ["worker": .failed])
        try #require(try store.result(upID)?.outcomes == ["app": .pending])
        try #require(await runtime.launchRequests == 2)
        let next = await daemon.handle(start)
        try #require(next.code == 0 && next.operationID != id)
        try #require(await runtime.launchRequests == 3)
        try #require(try await peer.perform(.inspect).transactions[global] == "demo")
        try #require(await peer.commits == 4)
        await peer.allow()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func localPublicationWithExhaustedCommit(cold: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/localPublicationWithExhaustedCommit" + (cold ? "/cold" : "")
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let setup = try await prepareExhaustedCommit()
        let files = try app
        let store = LocalStorage(home: home)
        let (peer, daemon, runtime) = (setup.peer, setup.daemon, setup.runtime)
        let (global, upID, clock) = (setup.global, setup.upID, setup.clock)

        // A local start commits independently. Fail the final publication
        // write once, leaving its VM alive and its original gate closed.
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER deny_worker_publication BEFORE UPDATE OF published ON operation_participants
                WHEN OLD.service='worker' BEGIN SELECT RAISE(ABORT,'worker publication unavailable'); END
                """
            )
        }
        let start = await daemon.handle(fixture.request(.project(.start, nil, ["worker"])))
        try files.db.update { try $0.execute("DROP TRIGGER deny_worker_publication") }
        try #require(start.code == 2, "\(start.stderr)")
        let startID = try #require(start.operationID)
        let pending = try files.pendingOperations()
        try #require(pending.count == 2)
        let local = try #require(pending.first { $0.localTargets?["worker"] != nil })
        try #require(local.committed)
        let worker = try await daemon.workspace("demo").existing("worker")
        try #require(await worker.state == .starting)
        try #require(try store.result(startID)?.outcomes == ["worker": .pending])

        if cold {
            try await checkColdSettlement(setup, workerRequest: startID)
            try trial.finish(.passed)
            return
        }

        await daemon.dropConfirmation(local.change.id)
        let key = ReconciliationTarget.transaction("demo", local.change.id)
        try #require(await daemon.discoverWork(.durable).contains(key))
        _ = await daemon.review(key)
        clock.advance(by: .seconds(1))
        _ = await daemon.review(key)
        try #require(await worker.state == .running)
        try #require(try store.result(startID)?.outcomes == ["worker": .achieved])
        try #require(try store.result(upID)?.outcomes == ["app": .pending])
        try #require(try files.pendingOperations().map(\.change.id) == [global])
        try #require(try await peer.perform(.inspect).transactions[global] == "demo")
        try #require(await peer.commits == 4)
        try #require(await runtime.launchRequests == 3)
        await peer.allow()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceContractStartupCommitOffline() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/startupCommitOffline"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = TransientCommitPeer()
        let first = try await fixture.setup(FakeRuntime(networkService: peer), clock: ManualClock())
        let files = try app
        let response = await first.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(response.code == 2)
        let operation = try #require(try files.pendingOperation())
        let id = try #require(try files.projectIdentity())
        try await first.shutdown()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let second = Daemon(home: home, runtime: runtime, catalog: await first.catalog, clock: clock)
        try await second.restore(StartupCleanup.run(in: home))
        let initial = try #require(try files.pendingOperation())
        let count = await peer.commits
        let restriction = await second.isolated["demo"]
        await peer.allow()
        let target = ReconciliationTarget.project("demo", id)
        for _ in 0..<3 {
            let durable = await second.discoverWork(.durable)
            if !durable.contains(target) { break }
            _ = await second.review(target)
            for delay in [1, 3, 10] {
                clock.advance(by: .seconds(delay))
                _ = await second.review(target)
            }
            clock.advance(by: .seconds(300))
        }
        let pending = try files.pendingOperation()
        let after = await peer.commits
        try #require(initial.change.id == operation.change.id)
        try #require(restriction != nil)
        try #require(pending == nil)
        try #require(after == count + 1)
        try await second.shutdown()
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test func resourceContractMixedRestartResults() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/mixedRestartResults"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let specs = ["a": fixture.offline, "y": fixture.offline, "z": fixture.connected]
        try await send(.project(.up, specs, []), to: daemon)
        let z = try await daemon.workspace("demo").existing("z")
        let a = try await daemon.workspace("demo").existing("a")
        let y = try #require(await runtime.guests[Owner(project: "demo", service: "y")])
        await y.rejectStop(true)
        await peer.interrupt(.restart, owner: z.owner)
        let result = await daemon.handle(fixture.request(.project(.restart, nil, [])))

        try #require(await a.state == .running)
        try #require(await z.state == .starting)
        try #require(result.stdout.contains("a"))
        try #require(!result.stderr.contains("a pending:"))
        try #require(result.stderr.contains("z pending:"))
        await y.rejectStop(false)
        if let binding = await peer.removed { try await peer.restore(binding) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}

extension LifecycleRegressionTests {
    @Test func resourceContractStagingWriteIsRetryable() throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/stagingWriteIsRetryable"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let old = files.parent.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let boot = BootConfig(spec: Spec(image: "app", command: ["run"]), digest: "sha", arguments: ["run"])
        let legacy: [String: Any] = [
            "project": "demo", "service": "app", "manuallyStopped": true, "version": 2,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
        ]
        try JSONSerialization.data(withJSONObject: legacy).write(
            to: old.appendingPathComponent("config.json")
        )
        try Data("disk".utf8).write(to: old.appendingPathComponent("rootfs.ext4"))
        try files.db.update {
            try $0.execute(
                """
                CREATE TRIGGER deny_stage BEFORE INSERT ON records
                WHEN NEW.namespace='migration-staging' BEGIN SELECT RAISE(ABORT, 'disk full'); END
                """
            )
        }
        let migration = try Migration(home: home, project: "demo")

        try #require(throws: (any Error).self) { try migration.run(automatic: true) }
        let stranded = try #require(
            try FileManager.default.contentsOfDirectory(atPath: files.root.path).first
        )
        let unknown = files.root.appendingPathComponent(stranded)
        let marker = unknown.appendingPathComponent("unowned")
        try Data("preserve".utf8).write(to: marker)
        try files.db.update { try $0.execute("DROP TRIGGER deny_stage") }
        try migration.run(automatic: true)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try Data(contentsOf: marker) == Data("preserve".utf8))
        let issues = try ContainerFiles.unindexedStorage(in: home)
        try #require(issues.values.contains { $0.description.contains(stranded) })
        try #require(try ServiceHome(home).hasPendingWork())
        try trial.finish(.passed)
    }

    @Test func resourceContractUnknownDiskIsLocal() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/unknownDiskIsLocal"])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await fixture.setup(FakeRuntime())
        try await send(.project(.up, ["app": fixture.offline], []), to: first)
        try await first.shutdown()
        let id = ContainerID()
        let unknown = try app.root.appendingPathComponent(id.description)
        try FileManager.default.createSymbolicLink(atPath: unknown.path, withDestinationPath: "missing")
        let projects = try StartupCleanup.run(in: home)
        try #require(projects["@disk/\(id)"] != nil)
        let second = Daemon(home: home, runtime: FakeRuntime(), catalog: await first.catalog)
        try await second.restore(projects)
        try await send(.project(.start, nil, []), to: second)
        try #require(try FileManager.default.destinationOfSymbolicLink(atPath: unknown.path) == "missing")
        try await second.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceContractResultSurvivesReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/resultSurvivesReplacement"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let created = try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let id = try #require(created.operationID)
        let old = try #require(try app.load()?.id)
        try await send(.project(.down, nil, []), to: daemon)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try #require(try app.load()?.id != old)
        try await daemon.shutdown()
        let next = Daemon(home: home, runtime: FakeRuntime(), catalog: await daemon.catalog)
        try await next.restore(StartupCleanup.run(in: home))
        let reply = await next.observeResult(id)
        try #require(reply.code == created.code && reply.stdout == created.stdout)
        try #require(reply.identities == created.identities)
        let store = LocalStorage(home: home)
        let receipt = try #require(try store.result(id))
        try #require(receipt.outcomes == ["app": .achieved])
        try #require(throws: Problem.self) {
            try store.capture(
                id,
                response: OperationResponse(code: 1, stdout: "", stderr: "", identities: nil)
            )
        }
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func resourceContractSettlesADeferredResult() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/settlesADeferredResult"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = InterruptedNetwork()
        let clock = ManualClock()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: clock)
        await peer.interrupt(.commit)
        let pending = await daemon.handle(fixture.request(.project(.up, ["app": fixture.connected], [])))
        try #require(pending.code == 2)
        let id = try #require(pending.operationID)
        let tx = try #require(try app.pendingOperation()?.change.id)
        try #require(await daemon.observeResult(id).code == 2)
        await peer.interrupt(nil)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations([tx])
        try #require(await daemon.observeResult(id).code == 0)
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["app": .achieved])
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


struct ResourceRuleTests {
    @Test func onlyOneOwnerCanActOnAnObservation() throws {
        let trial = try Evidence.Trial(["boundary/constructed/convergence/owners"])
        let id = ContainerID()
        func observe(
            _ demand: ProjectIntent.Demand,
            _ activation: ActivationStatus,
            vm: Bool = false,
            stopped: Bool = false,
            acquired: Bool = false,
            fenced: Bool = false,
            failed: String? = nil
        ) -> MemberFacts.Proposal {
            MemberFacts(
                demand: demand,
                activation: activation,
                ownsVM: vm,
                replacementStopped: stopped,
                allocationReady: acquired,
                stopRequested: fenced,
                dependencyFailed: failed
            ).proposal
        }

        try #require(observe(.preserve, .absent, vm: true) == .satisfied)
        try #require(observe(.replace, .absent, vm: true) == .stopReplacement)
        try #require(observe(.replace, .absent, stopped: true, failed: "db") == .unavailable("db"))
        try #require(observe(.replace, .absent, stopped: true) == .acquire)
        try #require(observe(.create, .absent, acquired: true) == .enroll)
        try #require(observe(.create, .waitingForDisk, acquired: true) == .createDisk)
        try #require(observe(.launch, .waitingForLog, acquired: true) == .checkpoint)
        try #require(observe(.launch, .prepared(id), acquired: true) == .dispatch)
        try #require(observe(.launch, .resident(id), vm: true, acquired: true) == .satisfied)
        try #require(observe(.remove, .absent, vm: true) == .fence)
        try #require(observe(.remove, .absent, vm: true, fenced: true) == .stop)
        try #require(observe(.remove, .absent, fenced: true) == .satisfied)
        try trial.finish(.passed)
    }

    @Test func pendingCandidateMustAccountForEveryKey() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/convergence/scope"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let launch = try await LaunchFixture(home: home)
        let intent = try ProjectIntent(launch.work, foreground: false)
        let name = launch.app.owner.service
        var status = try CandidateStatus(intent: intent, creating: [:])
        let target = try #require(status.members[name]?.target)
        let facts = try #require(status.members[name])
        for names in [[], [name, name], ["other"]] {
            try #require(throws: Problem.self) {
                try intent.validate(order: names, observations: [name: facts], failed: [])
            }
        }
        try #require(throws: Problem.self) {
            try intent.validate(order: [name], observations: ["other": facts], failed: [])
        }
        try #require(throws: Problem.self) {
            try intent.validate(order: [name], observations: [name: facts], failed: ["other"])
        }
        func observe(_ result: ResourceObservation, expecting key: ResourceKey) throws {
            let snapshot = CandidateSnapshot(intent, launch.change, status)
            try #require(snapshot.keys.filter(snapshot.enables) == [key])
            for other in snapshot.keys where other != key {
                try #require(throws: Problem.self) {
                    try status.record(result, from: other, for: intent, change: launch.change)
                }
                try #require(throws: Problem.self) {
                    try status.record(
                        .failed(target, "wrong owner"),
                        from: other,
                        for: intent,
                        change: launch.change
                    )
                }
            }
            try #require(status == snapshot.status)
            try status.record(result, from: key, for: intent, change: launch.change)
        }
        let tx = launch.id
        try observe(.container(target, .requireAllocation), expecting: .container(tx, target))
        try observe(.allocation(target, .acquired(nil)), expecting: .allocation(tx, target))
        try observe(.container(target, .enrolled), expecting: .container(tx, target))
        try observe(.disk(target, launch.disk), expecting: .disk(tx, target))
        let lease = try #require(await launch.app.currentLease())
        try observe(.allocation(target, .attached(lease)), expecting: .allocation(tx, target))
        try observe(.container(target, .resident(UUID())), expecting: .container(tx, target))
        try #require(CandidateSnapshot(intent, launch.change, status).canDecide)
        await launch.hold()
        try await launch.withdraw()
        try await launch.app.shutdown()
        try trial.finish(.passed)
    }
}


extension LifecycleRegressionTests {
    @Test func inventoryRejectsDuplicateAndRecreatedMembers() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/inventoryIdentity"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let workspace = await daemon.workspace("demo")
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        let original = try #require(try app.load()?.id)
        let plan = try await workspace.planRestoration([app])
        let registry = try InventoryRegistry([plan])
        try #require(throws: Problem.self) { try InventoryRegistry([plan, plan]) }
        var missing = plan
        missing.identities = [:]
        try #require(throws: Problem.self) { try InventoryRegistry([missing]) }

        try await send(.project(.down, nil, []), to: daemon)
        try await send(.project(.up, ["app": fixture.offline], []), to: daemon)
        try await #require(throws: Problem.self) { try await registry.current(original) }
        try await #require(throws: Problem.self) {
            try await ResourceInventory.reconcile(
                [plan],
                networks: runtime.networkService,
                mode: .reconcile(RestorationBudget(explicit: "demo"))
            )
        }
        try #require(await runtime.launchRequests == 2)
        try #require(try app.load()?.id != original)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func inventoryPublishesIndependentProjectsWhileOneLaunchIsSuspended(siblings: Bool) async throws {
        let trial = try Evidence.Trial([
            siblings
                ? "boundary/executed/convergence/inventorySiblingIndependence"
                : "boundary/executed/convergence/inventoryIndependence"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let prior = try await fixture.setup(FakeRuntime())
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        if siblings {
            _ = try await prior.workspace("demo").run(
                .up,
                specs: ["alpha": spec, "beta": spec],
                selected: []
            )
        } else {
            for name in ["alpha", "beta"] {
                _ = try await prior.workspace(name).run(.up, specs: ["app": spec], selected: [])
            }
        }
        try await prior.shutdown()

        let runtime = FakeRuntime()
        await runtime.pauseNextLaunch()
        let next = Daemon(home: home, runtime: runtime, catalog: await prior.catalog)
        let inventory = try StartupCleanup.run(in: home)
        let restoring = Task { try await next.restore(inventory) }
        try await runtime.waitForLaunch()
        do {
            try await waitFor("unrelated project publication") {
                guard let peer = await runtime.launchOwners.last, await runtime.launchRequests == 2 else {
                    return false
                }
                let other = try await next.workspace(peer.project).existing(peer.service)
                return await other.state == .running
            }
        } catch {
            await runtime.resumeLaunch()
            _ = try? await restoring.value
            throw error
        }
        await runtime.resumeLaunch()
        try await restoring.value
        try #require(await runtime.launchRequests == 2)
        try await next.shutdown()
        try trial.finish(.passed)
    }
}
