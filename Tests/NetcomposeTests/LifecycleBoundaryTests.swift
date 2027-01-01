import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor InterruptedLease: NetworkService {
    private var manager = FakeRuntime().networks
    func replaceNetworkService() { manager = FakeRuntime().networks }
    var deny = false
    var loseRelease: Bool?
    private(set) var acquisitions = 0
    private(set) var transfers = 0
    private var failConfirmation = false
    private var loseAdvance = false
    private var lateRelease: Lease?

    func interruptTransfer(of lease: Lease) {
        loseAdvance = true
        lateRelease = lease
    }

    func refuseHost(_ blocked: Bool) { deny = blocked }
    func loseReleaseReply(applied: Bool) { loseRelease = applied }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .advance = command { transfers += 1 }
        switch command {
        case .advance where loseAdvance:
            loseAdvance = false
            try await manager.perform(command)
            failConfirmation = true
            throw Problem("Transfer response lost")
        case .inspect where failConfirmation:
            failConfirmation = false
            throw Problem("Transfer observation lost")
        case .attach(let binding) where binding.lease.owner == lateRelease?.owner:
            if let old = lateRelease {
                try await manager.perform(.release(old))
                lateRelease = nil
            }
        case .acquire:
            acquisitions += 1
            if deny { throw HostUnavailable("Fixed network unavailable") }
        case .release:
            if let applied = loseRelease {
                loseRelease = nil
                if applied { try await manager.perform(command) }
                throw Problem("Release response lost")
            }
        default: break
        }
        return try await manager.perform(command)
    }
}


extension RecoveryContractTests {
    @Test(arguments: [false, true], [false, true])
    func stopConfirmsVMAndRechecksLostReleaseBeforeStart(applied: Bool, retryFirst: Bool) async throws {
        let order = retryFirst ? "retry then one launch" : "stopped pending then one launch"
        let trial = try Evidence.Trial(["boundary/executed/lostRelease/applied=\(applied) -> \(order)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedLease()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let old = try #require(try await network.perform(.inspect).leases[owner])
        await network.loseReleaseReply(applied: applied)

        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 2)
        try #require(try await project.existing("app").state == .stopped)
        try #require(await runtime.launches == 1)
        let report = await daemon.handle(request(.health))
        try #require(report.stdout.contains("Pending"))
        try #require(await network.acquisitions == 0)

        // A retry can release the original lease before start. Pin the
        // ordering so the expected allocation is independent of host load.
        try await clock.waitForAlarm(in: .seconds(1))
        if retryFirst {
            let member = try await project.existing("app")
            clock.advance(by: .seconds(1))
            try await LifecycleRegressionTests().waitFor("release confirmation") {
                await !member.obligations.contains(.release)
            }
            try #require(try await network.perform(.inspect).leases[owner] == nil)
            try #require(await runtime.launches == 1)
        }

        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        try #require(start.code == 0)
        let stopID = try #require(stop.operationID)
        let expected: OperationResult.Outcome = applied || retryFirst ? .achieved : .superseded
        try #require(try LocalStorage(home: home).result(stopID)?.outcomes == ["app": expected])
        let live = try #require(try await network.perform(.inspect).bindings[owner])
        try #require((live.lease.id != old.id) == (applied || retryFirst))
        try #require(await runtime.launches == 2)
        if applied || retryFirst {
            _ = try await network.perform(.release(old))
        } else {
            try await #require(throws: Problem.self) { try await network.perform(.release(old)) }
        }
        try #require(try await network.perform(.inspect).isActive(live))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func stopResultSurvivesFailedLeaseTransfer() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/stopResultSurvivesFailedLeaseTransfer"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedLease()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let original = try #require(try await network.perform(.inspect).leases[owner])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let target = try #require(try files.load()?.id)
        let store = LocalStorage(home: home)

        await network.loseReleaseReply(applied: false)
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        let id = try #require(stop.operationID)
        try #require(stop.code == 2)
        await network.interruptTransfer(of: original)
        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        try #require(start.code == 1)
        try #require(start.operationID != nil)
        try #require(try store.result(id)?.outcomes == ["app": .pending])
        try #require(try await network.perform(.inspect).leases[owner]?.id == original.id)

        // No second command is needed to settle the original stop.
        clock.advance(by: .seconds(1))
        _ = await daemon.review(.container(owner, target))
        try #require(try await network.perform(.inspect).leases[owner] == nil)
        try #require(try store.result(id)?.outcomes == ["app": .achieved])
        try #require(await daemon.observeResult(id).code == 0)
        try #require(await runtime.launchRequests == 1)

        await runtime.rejectLaunch(true)
        let failed = await daemon.handle(request(.project(.up, ["app": connected], ["app"])))
        try #require(failed.code == 1)
        try #require(await runtime.launchRequests == 2)
        try #require(try files.load()?.manuallyStopped == true)
        try #require(try store.result(id)?.outcomes == ["app": .achieved])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func lostReleaseAndTransferResponsesDoNotInvalidatePeers() async throws {
        let trial = try Evidence.Trial(["boundary/executed/transferLoss -> delay only the affected owner"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedLease()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime, clock: ManualClock())
        let demo = await daemon.workspace(owner.project)
        _ = try await demo.run(.up, specs: ["app": connected, "db": connected], selected: [])
        let api = Spec(
            image: image,
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "lan", subnet: "10.74.0.0/24"))]
        )
        let other = await daemon.workspace("other")
        _ = try await other.run(.up, specs: ["api": api], selected: [])
        let before = try await network.perform(.inspect)
        let db = try #require(before.bindings[Owner(project: owner.project, service: "db")])
        let remote = try #require(before.bindings[Owner(project: "other", service: "api")])
        let original = try #require(before.leases[owner])
        await network.loseReleaseReply(applied: false)
        try #require(await daemon.handle(request(.project(.stop, nil, ["app"]))).code == 2)
        await network.interruptTransfer(of: original)
        let start = request(.project(.start, nil, ["app"]))
        try #require(await daemon.handle(start).code == 1)
        try #require(await runtime.launchRequests == 3)
        let pending = try await network.perform(.inspect)
        try #require(pending.session == before.session && pending.isActive(db) && pending.isActive(remote))
        try #require(pending.bindings[owner] == nil)
        try #require(await daemon.handle(start).code == 0)
        let after = try await network.perform(.inspect)
        let current = try #require(after.bindings[owner])
        try #require(current.lease.id == original.id)
        try #require(await network.transfers == 1)
        try #require(after.isActive(current) && after.isActive(db) && after.isActive(remote))
        try #require(after.session == before.session && after.transactions.isEmpty)
        try #require(await runtime.launchRequests == 4)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: RestartPolicy.examples(limit: 1))
    func failedStartAndFreshDaemonPolicyAreIndependent(_ policy: RestartPolicy) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/afterSubnetFailure/\(policy.text) -> only fresh policy may launch"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedLease()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let spec = Spec(image: image, command: ["run"], restart: policy, networks: connected.networks)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        _ = try await project.run(.stop, selected: [])

        await network.refuseHost(true)
        let failed = await daemon.handle(request(.project(.start, nil, ["app"])))
        try #require(failed.code == 1)
        await network.refuseHost(false)
        await network.replaceNetworkService()
        try #require(await daemon.reconcile(.networkChanged).code == 0)
        clock.advance(by: .seconds(3600))
        _ = await daemon.handle(request(.health))
        try #require(await runtime.launches == 1)
        try #require(await network.acquisitions == 1)
        try await daemon.shutdown()

        let restored = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await restored.restore(StartupCleanup.run(in: home))
        try #require(await runtime.launches == (policy == .always ? 2 : 1))
        try #require(await network.acquisitions == 1)
        try await restored.shutdown()
        try trial.finish(.passed)
    }


    @Test func pendingPolicyExitUsesOneObservationForStatusAndCount() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/policyCount"])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let worker = Spec(image: image, command: ["run"], restart: .onFailure(1))
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": worker], selected: [])
        let guest = try #require(await runtime.guests[owner])
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let status = await daemon.handle(request(.health)).stdout
        try #require(status.contains("demo/app: restarting (exit "))
        try #require(status.contains("pending operations 1,"))
        try #require(!status.contains("demo: Healthy"))
        _ = try await workspace.run(.stop, selected: [])
        let settled = await daemon.handle(request(.health)).stdout
        try #require(!settled.contains("restarting"))
        try #require(settled.contains("pending operations 0,"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test(arguments: [true, false])
    func exitRetryUsesOnlyTheOriginalOwner(cancel: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/ownerRetry/cancel=\(cancel) -> preserve dependency and lease lifetime"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        let worker = Spec(
            image: image,
            command: ["run"],
            restart: .onFailure(1),
            networks: connected.networks,
            dependsOn: ["db"]
        )
        _ = try await workspace.run(.up, specs: ["app": worker, "db": offline], selected: [])
        _ = try await workspace.run(.stop, selected: ["db"])
        let guest = try #require(await runtime.guests[owner])
        let original = try #require(try await runtime.networks.perform(.inspect).leases[owner])
        await guest.exit(7)
        try await clock.waitForAlarm(in: .milliseconds(100))
        let waiting = try await runtime.networks.perform(.inspect)
        try #require(waiting.leases[owner] == original)
        try #require(waiting.bindings[owner] == nil)
        try #require(waiting.names[owner] == nil)
        try #require(await daemon.handle(request(.status)).stdout.contains("restarting"))
        try #require(await daemon.handle(request(.health)).stdout.contains("restarting"))
        try #require(clock.pending == 1)

        if cancel {
            _ = try await workspace.run(.stop, selected: ["app"])
            clock.advance(by: .seconds(60))
        } else {
            clock.advance(by: .milliseconds(100))
            let deadline = ContinuousClock.now + .seconds(5)
            while await runtime.launches != 3 {
                try #require(ContinuousClock.now < deadline)
                await Task.yield()
            }
            let next = try #require(await runtime.guests[owner])
            let active = try #require(try await runtime.networks.perform(.inspect).leases[owner])
            try #require(active.id == original.id)
            await next.exit(9)
            while try await workspace.existing("app").lastExit != 9 {
                try #require(ContinuousClock.now < deadline)
                await Task.yield()
            }
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while try await runtime.networks.perform(.inspect).leases[owner] != nil {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        try #require(try await workspace.existing("db").state == .stopped)
        try #require(await runtime.launchRequests == (cancel ? 2 : 3))
        try #require(await !daemon.handle(request(.status)).stdout.contains("restarting"))
        try #require(await !daemon.handle(request(.health)).stdout.contains("restarting"))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func mixedResultsKeepThePendingOperationRegardlessOfOrder(reverse: Bool) throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/mixedOutcome/reverse=\(reverse) -> failure wins, pending retained"
        ])
        let id = TransactionID()
        let pending = RecoveryPending(transaction: id, cause: Problem("Awaiting commit"))
        var result = ServiceResults()
        try #require(result.code == 0)
        if reverse { result.record(Problem("Rejected"), for: "db") }
        result.record(pending, for: "worker")
        try #require(result.code == (reverse ? 1 : 2))
        if !reverse { result.record(Problem("Rejected"), for: "db") }
        try #require(result.code == 1)
        try #require(result.confirmations == [id])
        try #require(result.description.contains("worker pending"))
        try #require(result.description.contains("db: Rejected"))
        try trial.finish(.passed)
    }


    @Test(arguments: [Int32(0), 7])
    func shortGuestExitCannotPublishOrRelaunchBeforeGroupDecision(_ code: Int32) async throws {
        let trial = try Evidence.Trial(["boundary/executed/shortGuest/\(code) -> hold until publication"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["resident": offline], selected: [])
        let resident = try await workspace.existing("resident")
        let job = Spec(image: image, command: ["job"], restart: .onFailure(1))
        let service = Spec(image: image, command: ["serve"], dependsOn: ["job"])
        let specs = ["job": job, "service": service, "resident": offline]
        await runtime.pauseNextLaunch(after: 1)
        let launch = Task { try await workspace.run(.up, specs: specs, selected: []) }
        try await runtime.waitForLaunch()
        let member = try await workspace.existing("job")
        let guest = try #require(await runtime.current)
        await guest.exit(code)
        clock.advance(by: .seconds(60))
        let visible = await member.state
        let residentState = await resident.state
        let attempts = await runtime.launchRequests
        let pending = clock.pending
        let hidden = try? await member.openLogs()
        let blocked = try? await member.execute(["true"], mode: .detached)
        await runtime.resumeLaunch()
        _ = try await launch.value
        try #require(visible == .starting && residentState == .running)
        try #require(attempts == 3 && pending == 0)
        try #require(hidden == nil && blocked == nil)
        let limit = ContinuousClock.now + .seconds(3)
        while await member.lastExit != code {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        try #require(await member.status.restartPending == (code != 0))
        try #require(await runtime.launchRequests == 3)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func unpublishedOutputDoesNotLeakIntoThePreviousLog() async throws {
        let trial = try Evidence.Trial(["boundary/executed/rollbackLogs -> retain only committed bytes"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        _ = try await project.run(.up, specs: ["app": offline], selected: [])
        _ = try await project.run(.stop, selected: [])
        let log = try files.directory.appendingPathComponent("stdout.log")
        let previous = Data("published".utf8)
        try previous.write(to: log)

        let failing = Spec(image: image, command: ["fail-boot"], dependsOn: ["app"])
        await runtime.pauseNextLaunch(after: 1)
        let group = Task {
            try await project.run(.up, specs: ["app": offline, "worker": failing], selected: [])
        }
        try await runtime.waitForLaunch()
        let writer = try FileHandle(forWritingTo: log)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("unpublished".utf8))
        try writer.close()
        await runtime.resumeLaunch()
        try await #require(throws: Problem.self) { try await group.value }
        try #require(try Data(contentsOf: log) == previous)
        try #require(try !ContainerFiles.hasUnpublishedLogs(in: home))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func diskRetiresEvenWhenTheNetworkCommitReplyIsLost() async throws {
        let trial = try Evidence.Trial(["boundary/executed/downCommit -> retire before network confirmation"])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let disk = try files.directory
        await network.interrupt(.commit)
        let result = await daemon.handle(request(.project(.down, nil, [])))
        try #require(result.code == 2)
        try #require(try files.pendingOperation()?.committed == true)
        try #require(try files.load() == nil)
        try #require(!FileManager.default.fileExists(atPath: disk.path))
        await network.interrupt(nil)
        try await clock.waitForAlarm(in: .seconds(1))
        let tasks = await daemon.confirmations
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations(Set(tasks.keys))
        try #require(try files.pendingOperation() == nil)
        try #require(try await network.perform(.inspect).leases.isEmpty)
        try #require(await runtime.launchRequests == 1)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func statusDistinguishesRetiredDiskFromRecreatedService() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retiredStatus -> no stale service in ps"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        _ = try await workspace.run(.up, specs: ["app": offline], selected: [])
        let old = try #require(try files.load()?.id)
        let fault = try WriteInterruption(in: home, diskCleanup: .before)
        let result = await daemon.handle(request(.project(.down, nil, [])))
        try fault.remove()
        try #require(result.code == 0 && fault.observed(result.stderr))
        _ = try await workspace.run(.up, specs: ["app": offline], selected: [])
        let live = try #require(try files.load())
        try #require(live.id != old)
        let status = await daemon.handle(request(.health))
        try #require(status.stdout.contains("demo/app \(old): Pending disk removal"))
        let ps = await daemon.handle(request(.status))
        try #require(ps.stdout.contains("app\trunning"))
        try #require(!ps.stdout.contains(old.description))
        try #require(ps.stdout.split(separator: "\n").count == 2)
        let journal = RetirementJournal(home: home)
        let entry = try #require(try journal.pending().first)
        try #require(entry.id == old)
        try await clock.waitForAlarm(in: .seconds(1))
        clock.advance(by: .seconds(1))
        try await LifecycleRegressionTests().waitFor("only old disk reclaimed") {
            try journal.pending().isEmpty
        }
        try #require(try files.load() == live)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func detachedUpContinuesAfterItsOnlyWaiterLeaves() async throws {
        let trial = try Evidence.Trial(["boundary/executed/detachedUp -> accepted launch survives disconnect"]
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        await runtime.pauseNextLaunch()
        let command = request(.project(.up, ["app": offline], []))
        let client = Task { await daemon.handle(command) }
        try await runtime.waitForLaunch()
        client.cancel()
        let response = await client.value
        await runtime.resumeLaunch()
        try #require(response.code == 1)
        try #require(await !runtime.pausedLaunchWasCancelled)
        let deadline = ContinuousClock.now + .seconds(4)
        while try await project.existing("app").state != .running {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        try #require(await runtime.launchRequests == 1)
        try #require(try ContainerFiles.pending(in: home).isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func stopAfterLostCommitDoesNotUndoOtherParticipants() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/stopAfterDecision -> preserve independent participant"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let workspace = await daemon.workspace(owner.project)
        await network.interrupt(.commit)
        let launch = request(.project(.up, ["app": connected, "peer": connected], []))
        try #require(await daemon.handle(launch).code == 2)
        let peer = try await workspace.existing("peer")
        try #require(await peer.state == .starting)
        let prior = try #require(try await network.perform(.inspect).bindings[peer.owner])
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(stop.code == 0)
        await network.interrupt(nil)
        try await clock.waitForAlarm(in: .seconds(1))
        let confirmations = await daemon.confirmations
        clock.advance(by: .seconds(1))
        try await daemon.waitForConfirmations(Set(confirmations.keys))

        try #require(try await workspace.existing("app").state == .stopped)
        try #require(await peer.state == .running)
        try #require(try await network.perform(.inspect).isActive(prior))
        try #require(await runtime.launchRequests == 2)
        try #require(try ContainerFiles.pending(in: home).isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func downDoesNotDispatchAnInterruptedRestart(unresolvedOperation: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/constructed/downDuringRestart/pending=\(unresolvedOperation) -> no new guest"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let pending = try await files.prepare(runtime.resolve(spec), runtime: runtime)
        let saved = try files.activatedFixture(pending)
        let requestID = TransactionID()
        let targets = [owner.service: saved.id]
        _ = try files.begin(
            NetworkChange(id: requestID, project: owner.project, requests: [:]),
            deleting: [:],
            declaration: nil,
            restarting: targets,
            localTargets: targets
        )
        try files.recordLaunch(saved.id, request: requestID, attempt: UUID())
        if !unresolvedOperation { try files.simulateCompletion(requestID) }
        let project = await daemon.workspace(owner.project)
        _ = try await project.planRestoration([files])

        let result = await daemon.handle(request(.project(.down, nil, [owner.service])))
        try #require(result.code == 0, "\(result.stderr)")
        try #require(await runtime.launchRequests == 0)
        try #require(try files.load() == nil)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test func stopInterruptsAnUncommittedGroup() async throws {
        let trial = try Evidence.Trial(["boundary/executed/stopDuringUp -> abort unpublished group"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let specs = ["a": offline, "b": offline]
        await runtime.pauseNextLaunch(after: 1)

        let up = Task { await daemon.handle(request(.project(.up, specs, []))) }
        try await runtime.waitForLaunch()
        let stop = Task { await daemon.handle(request(.project(.stop, nil, ["b"]))) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !runtime.pausedLaunchWasCancelled && ContinuousClock.now < deadline {
            await Task.yield()
        }
        await runtime.resumeLaunch()

        let rejected = await up.value
        let stopped = await stop.value
        try #require(rejected.code == 1, "\(rejected.stderr)")
        try #require(stopped.code == 0, "\(stopped.stderr) after \(rejected.stderr)")
        try #require(await project.status().isEmpty)
        try #require(try ContainerFiles.existing(in: home).isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
