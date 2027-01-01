import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import Testing

import struct ContainerizationOCI.Descriptor
import struct ContainerizationOCI.MediaTypes

@testable import Application
@testable import Images
@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

// Fault scenarios spawn processes and perform synchronous disk writes.
// Keep their interleavings inside each scenario independent of host load.
@Suite(.serialized)
struct RecoveryContractTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let lan = NetworkConfig(name: "lan", subnet: "10.72.0.0/24")
    let owner = Owner(project: "demo", service: "app")
    let image = "docker.io/library/demo:1"

    var connected: Spec { Spec(image: image, command: ["run"], networks: [Attachment(lan)]) }
    var offline: Spec { Spec(image: image, command: ["run"]) }

    private struct NoBuild: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            throw Problem("Unexpected build")
        }
    }

    func setup(_ runtime: FakeRuntime, clock: any LifecycleClock = ContinuousClock()) async throws -> Daemon {
        let daemon = try await makeDaemon(runtime, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        return daemon
    }

    func makeDaemon(
        _ runtime: FakeRuntime,
        clock: any LifecycleClock = ContinuousClock()
    ) async throws -> Daemon {
        let catalog = try await makeCatalog(in: home)
        return Daemon(home: home, runtime: runtime, catalog: catalog, clock: clock)
    }

    func makeCatalog(in root: URL) async throws -> ImageCatalog {
        let catalog = try ImageCatalog(path: root.appendingPathComponent("images"), builder: NoBuild())
        let descriptor = Descriptor(
            mediaType: MediaTypes.index,
            digest: "sha256:" + String(repeating: "a", count: 64),
            size: 100
        )
        try await catalog.store.create(description: .init(reference: image, descriptor: descriptor))
        return catalog
    }

    func request(_ command: Request.Command) -> Request {
        Request(project: owner.project, service: "", command: command)
    }


    @Test(arguments: [Fault.commit, .cleanup])
    func lostReplyAfterDisconnectStopsOnlyTheForegroundTargets(_ fault: Fault) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["resident": offline], selected: [])
        let resident = try #require(await runtime.current)
        let definition = ProjectSpec(name: owner.project, services: ["app": connected, "resident": offline])
        let command = request(.foregroundUp(definition, selected: ["app"], build: false))
        let io = SessionIO { _, _ in }
        await network.interrupt(fault, io: io)

        let result = await daemon.endpoint.streams.stream(command, io: io)
        #expect(io.disconnected)
        #expect(result == (fault == .commit ? 2 : 0))
        let member = try await project.existing("app")
        if fault == .commit {
            try await clock.waitForAlarm(in: .seconds(1))
            let tasks = await daemon.confirmations
            clock.advance(by: .seconds(1))
            try await daemon.waitForConfirmations(Set(tasks.keys))
        }
        #expect(await member.state == .stopped)
        #expect(await resident.code == nil)
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        #expect(try files.load()?.manuallyStopped == true)
        #expect(try ContainerFiles.pending(in: home).isEmpty)
        #expect(try await network.perform(.inspect).transactions.isEmpty)
        try await daemon.shutdown()
    }

    @Test func daemonRestartWhileAwaitingCommitRetainsTheForegroundStop() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: [Attachment(lan)])
        let definition = ProjectSpec(name: owner.project, services: ["app": spec])
        let io = SessionIO { _, _ in }
        await network.interrupt(.commit, io: io)
        let command = request(.foregroundUp(definition, selected: [], build: false))
        try #require(await daemon.endpoint.streams.stream(command, io: io) == 2)
        try await daemon.shutdown()
        let pending = try #require(try ContainerFiles.pending(in: home)[owner.project])
        #expect(pending.committed)
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        #expect(try files.load()?.id == pending.foreground?["app"])

        let restart = Daemon(home: home, runtime: runtime, catalog: await daemon.catalog)
        try await restart.restore(StartupCleanup.run(in: home))
        #expect(try files.load()?.manuallyStopped == true)
        #expect(try files.interruptedStops().isEmpty)
        #expect(try ContainerFiles.pending(in: home).isEmpty)
        #expect(await runtime.launches == 1)
        try await restart.shutdown()
    }

    @Test func unrelatedConnectedServiceDoesNotBlockOfflineCommands() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let daemon = try await setup(FakeRuntime(networkService: network))
        let definition = ProjectSpec(name: owner.project, services: ["app": connected, "local": offline])
        let up = request(.up(definition, selected: ["app"], build: false))
        try #require(await daemon.handle(up).code == 0)
        await network.interrupt(.offline)

        let local = request(.up(definition, selected: ["local"], build: false))
        #expect(await daemon.handle(local).code == 0)
        for action in [Action.stop, .start, .restart, .down] {
            #expect(await daemon.handle(request(.project(action, nil, ["local"]))).code == 0)
        }
        #expect(await network.offlineCalls == 0)
        #expect(try ContainerFiles.pending(in: home).isEmpty)
        await network.interrupt(nil)
        #expect(await daemon.handle(request(.project(.down, nil, []))).code == 0)
        try await daemon.shutdown()
    }


    @Test func retryAfterFirstRemovalFailedDoesNotResubmitReleasedLeases() async throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["a": connected, "b": connected], selected: [])
        let first = try ContainerFiles(home: home, project: owner.project, service: "b").directory
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: first.path)
        await #expect(throws: (any Error).self) { try await project.run(.down, selected: []) }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.path)
        #expect(try await runtime.networks.perform(.inspect).leases.isEmpty)
        _ = try await project.run(.down, selected: [])
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        try await daemon.shutdown()
    }

    @Test func deletionRetryRechecksOwnershipUntilTheDirectoryIsRetired() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: "app")
        let directory = try files.directory
        let config = directory.appendingPathComponent("config.json")
        let saved = try Data(contentsOf: config)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        await #expect(throws: RecoveryPending.self) { try await project.run(.down, selected: []) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var fields = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        fields["service"] = "replacement"
        try JSONSerialization.data(withJSONObject: fields).write(to: config)
        let journal = RetirementJournal(home: home)
        let receipt = try #require(try journal.pending().first)
        #expect(throws: PendingDiskRemoval.self) { try journal.purge(receipt, automatic: false) }
        #expect(fm.fileExists(atPath: directory.appendingPathComponent("rootfs.ext4").path))
        try saved.write(to: config)
        try journal.purge(receipt, automatic: false)
        #expect(try journal.pending().isEmpty)
        _ = try await project.run(.down, selected: [])
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        try await daemon.shutdown()
    }


    @Test(arguments: [false, true])
    func partialUpRejectsNewFixedAddressHeldByADynamicLease(stopped: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let held = try #require(try await project.existing("app").interfaceSnapshot?.1.first?.ip)
        if stopped { _ = try await project.run(.stop, selected: []) }
        let fixed = Spec(image: image, command: ["run"], networks: [Attachment(lan, ip: held)])
        let next = ["app": connected, "later": fixed]
        let store = try NetworkReservationStore(home: home, project: owner.project)
        if stopped {
            try await project.preflightUp(next, selected: ["app"])
            _ = try await project.run(.up, specs: next, selected: ["app"])
            #expect(try store.load().services["later"]?[lan.name] == held)
            #expect(try await project.existing("app").interfaceSnapshot?.1.first?.ip != held)
        } else {
            await #expect(throws: Problem.self) { try await project.preflightUp(next, selected: ["app"]) }
            await #expect(throws: Problem.self) { try await project.run(.up, specs: next, selected: ["app"]) }
            #expect(try store.load().services.isEmpty)
        }
        try await daemon.shutdown()
    }


    @Test func manualRecoveryHonorsManualStopEvenForAlways() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        _ = try await project.run(.stop, selected: [])
        #expect(await daemon.reconcile(.project("demo")).code == 0)
        #expect(try await project.existing("app").state == .stopped)
        #expect(await runtime.launches == 1)
        try await daemon.shutdown()
    }

    @Test func recoveryDoesNotReportSuccessForBrokenReservations() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup(FakeRuntime())
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let store = try NetworkReservationStore(home: home, project: owner.project)
        try store.db.update { try $0.write(store.key, Data("invalid".utf8)) }
        let result = await daemon.reconcile(.project("demo"))
        #expect(result.code != 0)
        #expect(result.stderr.contains("Invalid network reservations"))
        _ = try await project.run(.down, selected: [])
        try await daemon.shutdown()
    }

    @Test func networkOnlyTransactionIsAbortedWithinItsProject() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let other = Owner(project: "other", service: "app")
        let change = NetworkChange(project: owner.project, requests: [owner: connected.networks])
        let unrelated = NetworkChange(project: other.project, requests: [other: []])
        try await runtime.networks.perform(.prepare(change))
        try await runtime.networks.perform(.prepare(unrelated))

        #expect(await daemon.reconcile(.project("demo")).code == 0)
        let after = try await runtime.networks.perform(.inspect)
        #expect(after.transactions == [unrelated.id: other.project])
        #expect(after.leases[owner] == nil)
        #expect(await daemon.handle(request(.project(.up, ["app": connected], []))).code == 0)
        try await daemon.shutdown()
    }

    @Test(arguments: [false, true])
    func repairRetiresOnlyStaleAttachments(commitPending: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let specs = ["app": connected, "live": connected]
        _ = try await project.run(.up, specs: specs, selected: ["app"])
        let app = try #require(await runtime.current)
        await app.loseDetach()
        _ = try await project.run(.up, specs: specs, selected: ["live"])
        let state = try await runtime.networks.perform(.inspect)
        let lease = try #require(state.leases[owner])
        let live = try #require(state.bindings[Owner(project: owner.project, service: "live")])
        await #expect(throws: PendingNetworkRelease.self) { try await project.run(.stop, selected: ["app"]) }
        if commitPending {
            _ = try await project.run(.down, selected: ["app"])
        }
        clock.advance(by: .seconds(1))
        let result = await daemon.reconcile(.project("demo"))
        #expect(result.code == 0)
        let after = try await runtime.networks.perform(.inspect)
        #expect(after.bindings.count == 1 && after.isActive(live))
        #expect(after.transactions.isEmpty)
        if commitPending {
            #expect(after.leases[owner] == nil)
        } else {
            let binding = NetworkBinding(lease)
            await #expect(throws: Problem.self) { try await runtime.networks.perform(.attach(binding)) }
            #expect(after.leases[owner] == nil)
            _ = try await project.run(.down, selected: ["app"])
        }
        try await daemon.shutdown()
    }
}

enum Fault: Sendable { case commit, cleanup, offline, lostPrepare, holdInspection, reset }

actor InterruptedNetwork: NetworkService {
    let inspecting = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    var reserved: Set<String> { get async { await manager.reservedSubnets() } }
    private(set) var resets = 0
    private(set) var rejectedResets = 0
    private(set) var allocations = 0
    private var unavailable = false

    func denyReservations(_ value: Bool) { unavailable = value }
    private let manager = FakeRuntime().networks
    private var fault: Fault?
    private var io: SessionIO?
    private var commitInterruption: (@Sendable () async throws -> Void)?

    func onLostCommit(_ interrupt: @escaping @Sendable () async throws -> Void) {
        fault = .commit
        commitInterruption = interrupt
    }
    private var drops = 0
    private(set) var offlineCalls = 0

    func interrupt(_ fault: Fault?, io: SessionIO? = nil) {
        self.fault = fault
        self.io = io
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        if fault == .commit && drops == 1 {
            drops += 1
            throw Problem("Lost decision observation")
        }
        return try await perform(.inspect)
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .restore(let requests) = command, !requests.isEmpty {
            allocations += 1
            if unavailable { throw HostUnavailable("No host networks") }
        }
        if case .inspect = command, fault == .holdInspection {
            fault = nil
            inspecting.continuation.finish()
            for await _ in resume.stream {}
        }
        if case .handoff = command {
            if fault == .reset {
                rejectedResets += 1
                throw Problem("Reset unavailable")
            }
            resets += 1
        }
        if fault == .offline {
            offlineCalls += 1
            throw Problem("offline")
        }
        let response = try await manager.perform(command)
        switch command {
        case .prepare where fault == .lostPrepare:
            fault = .offline
            throw Problem("Lost prepare response")
        case .commit where fault == .commit && drops < 2,
            .exclude(_, nil) where fault == .cleanup && drops == 0:
            drops += 1
            if drops == 1 { try await commitInterruption?() }
            commitInterruption = nil
            io?.disconnect()
            throw Problem("lost reply")
        default: return response
        }
    }
}
