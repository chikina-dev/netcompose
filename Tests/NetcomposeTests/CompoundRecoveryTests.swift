import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import ServiceManager
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension RecoveryContractTests {
    @Test func restartRequiresEveryLiveInterfaceBeforeStoppingAnyVM() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let specs = ["app": connected, "worker": offline]
        _ = try await project.run(.up, specs: specs, selected: ["app"])
        let first = try #require(await runtime.current)
        _ = try await project.run(.up, specs: specs, selected: ["worker"])
        let second = try #require(await runtime.current)

        await network.interrupt(.offline)
        let restart = request(.project(.restart, nil, []))
        #expect(await daemon.handle(restart).code == 1)
        #expect(await first.code == nil)
        #expect(await second.code == nil)
        #expect(try ContainerFiles.pending(in: home).isEmpty)
        #expect(await daemon.handle(request(.project(.down, nil, ["app"]))).code == 1)
        #expect(await daemon.handle(request(.project(.restart, nil, ["worker"]))).code == 0)

        await network.interrupt(nil)
        let result = await daemon.handle(restart)
        #expect(result.code == 0, "\(result.stderr)")
        #expect(await first.code == 0)
        try await daemon.shutdown()
    }

    @Test func lateDetachCannotInvalidateTheReplacementBinding() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let first = try #require(try await runtime.networks.perform(.inspect).bindings[owner])
        _ = try await project.run(.restart, selected: [])
        let second = try #require(try await runtime.networks.perform(.inspect).bindings[owner])
        #expect(first.lease.id == second.lease.id)
        #expect(first.lease.links == second.lease.links)
        #expect(first.lease.registration?.generation != second.lease.registration?.generation)
        #expect(first.id != second.id)
        await #expect(throws: Problem.self) { try await runtime.networks.perform(.detach(first)) }
        #expect(try await runtime.networks.perform(.inspect).isActive(second))
        try await runtime.networks.perform(.detach(second))
        #expect(await daemon.reconcile(.project("demo")).code != 0)
        #expect(try await project.existing("app").state == .running)
        try await daemon.shutdown()
    }

    @Test func failedStopAndMissingDiskMustBothBeResolved() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let vm = try #require(await runtime.current)
        await vm.rejectStop(true)
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.handle(request(.project(.stop, nil, []))).code == 1)
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(await vm.code == nil)

        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let disk = try files.directory.appendingPathComponent("rootfs.ext4")
        let held = home.appendingPathComponent("held")
        try FileManager.default.moveItem(at: disk, to: held)
        await vm.rejectStop(false)
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(await vm.code == 0)
        try FileManager.default.moveItem(at: held, to: disk)
        #expect(await daemon.reconcile(reconciliation).code == 0)
        #expect(try await project.existing("app").state == .stopped)
        #expect(try files.load()?.manuallyStopped == true)

        try FileManager.default.moveItem(at: disk, to: held)
        #expect(await daemon.reconcile(reconciliation).code != 0)
        try FileManager.default.moveItem(at: held, to: disk)
        #expect(await daemon.reconcile(reconciliation).code == 0)
        try await daemon.shutdown()
    }


    @Test func lostPrepareDoesNotBlockLocalWorkOrForgetCompensation() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected, "local": offline], selected: [])
        await network.interrupt(.lostPrepare)
        let down = request(.project(.down, nil, ["app"]))
        #expect(await daemon.handle(down).code != 0)
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        #expect(try files.pendingAbort() != nil)
        #expect(try files.pendingOperation() == nil)
        #expect(await daemon.handle(request(.project(.restart, nil, ["local"]))).code == 0)
        #expect(try await project.existing("app").state == .running)
        await network.interrupt(nil)
        #expect(await daemon.reconcile(.project("demo")).code == 0)
        #expect(try files.pendingAbort() == nil)
        #expect(try await network.perform(.inspect).transactions.isEmpty)
        #expect(await daemon.handle(down).code == 0)
        try await daemon.shutdown()
    }

    @Test func coldRecoverySurvivesNetworkOutageAndAllowsUnrelatedStop() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = InterruptedNetwork()
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await makeDaemon(runtime, clock: ManualClock())
        let spec = Spec(image: image, command: ["run"], restart: .unlessStopped, networks: [Attachment(lan)])
        let file = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let pending = try await file.prepare(runtime.resolve(spec), runtime: runtime)
        _ = try file.activatedFixture(pending)
        let defined = try await network.perform(.define(file.networkDefinition()))
        let registration = try #require(defined.registrations[owner])
        let lease = try #require(
            try await network.perform(.acquire(.init(registration: registration))).leases[owner]
        )
        let binding = NetworkBinding(lease)
        _ = try await network.perform(.attach(binding))
        _ = try await network.perform(.activate(binding))
        await network.interrupt(.offline)
        try await daemon.restore(StartupCleanup.run(in: home))
        let other = await daemon.workspace("other")
        _ = try await other.run(.up, specs: ["worker": offline], selected: [])
        await network.interrupt(nil)
        await runtime.pauseNextLaunch()
        let reconciliation = Daemon.Reconciliation.project("demo")
        let task = Task { await daemon.handle(request(.project(.start, nil, ["app"]))) }
        try await runtime.waitForLaunch()
        let stop = Request(project: "other", service: "", command: .project(.stop, nil, []))
        #expect(await daemon.handle(stop).code == 0)
        await runtime.resumeLaunch()
        #expect(await task.value.code == 0)
        let state = try await network.perform(.inspect)
        let active = try #require(state.bindings[owner])
        #expect(active.lease.id == lease.id)
        #expect(active.lease.links == lease.links)
        #expect(state.isActive(active))
        #expect(active != binding)
        #expect(await daemon.reconcile(reconciliation).code == 0)
        #expect(try await other.existing("worker").state == .stopped)
        try await daemon.shutdown()
    }


    @Test func builderPrepareLossIsRepairedOnlyByHomeRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        _ = await daemon.workspace(owner.project)
        let link = Attachment(lan)
        let id = BuilderID()
        let lease = try await runtime.networks.registerBuilder(id, link: link)
        try await runtime.networks.perform(.attach(NetworkBinding(lease)))
        #expect(await daemon.reconcile(.project("demo")).code == 0)
        let protected = try await runtime.networks.perform(.inspect)
        #expect(protected.registrations[.builder]?.identity == .builder(id))
        #expect(protected.transactions.isEmpty)

        #expect(await daemon.reconcile(.networkChanged).code == 0)
        let state = try await runtime.networks.perform(.inspect)
        #expect(state.registrations[.builder] == nil)
        #expect(state.leases[.builder] == nil)
        let next = BuilderID()
        _ = try await runtime.networks.registerBuilder(next, link: link)
        try await runtime.networks.unregisterBuilder(next)
        try await daemon.shutdown()
    }

    @Test func launchdIdentityDoesNotChangeWhenHomeIsCreated() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("nested/home")
        let initial = ServiceManager(home: path).daemonSettings
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let registered = ServiceManager(home: path).daemonSettings
        #expect(initial["Label"] as? String == registered["Label"] as? String)
        #expect(initial["StandardErrorPath"] as? String == registered["StandardErrorPath"] as? String)
    }

    @Test(arguments: ["operations", "containers/demo"])
    func damagedRowIsIsolatedAndReevaluatedAfterRepair(namespace: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let spec = Spec(image: image, command: ["run"], restart: .always)
        for name in ["demo", "healthy"] {
            let workspace = await previous.workspace(name)
            _ = try await workspace.run(.up, specs: ["app": spec], selected: [])
        }
        try await previous.shutdown()
        let db = Database(home: home)
        if namespace == "operations" {
            let files = try ContainerFiles(home: home, project: "demo", service: "app")
            _ = try files.begin(
                NetworkChange(project: "demo", requests: [:]),
                deleting: [:],
                declaration: nil
            )
        }
        let key = Key<String>(namespace, namespace == "operations" ? "demo" : "app")
        let saved = try db.read { try $0.data(key) }
        try db.update { try $0.write(key, Data("broken".utf8)) }

        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let healthy = Request(project: "healthy", service: "", command: .status)
        #expect(await daemon.handle(healthy).stdout.contains("running"))
        #expect(await daemon.handle(request(.status)).code != 0)
        #expect(
            await daemon.handle(Request(project: "", service: "", command: .health)).stdout.contains(
                "isolated projects 1"
            )
        )
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(await daemon.handle(healthy).stdout.contains("running"))

        try db.update { try $0.write(key, saved) }
        #expect(await daemon.handle(request(.project(.start, nil, ["app"]))).code == 0)
        #expect(await daemon.handle(request(.status)).stdout.contains("running"))
        #expect(
            await daemon.handle(Request(project: "", service: "", command: .health)).stdout.contains(
                "isolated projects 0"
            )
        )
        #expect(await runtime.launches == 4)
        try await daemon.shutdown()
    }

    @Test func interruptedDeletionSurvivesRestartAndPermissionRepair() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        let runtime = FakeRuntime()
        let previous = try await setup(runtime)
        let project = await previous.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        let directory = try ContainerFiles(home: home, project: owner.project, service: "app").directory
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let down = request(.project(.down, nil, []))
        #expect(await previous.handle(down).code == 0)
        #expect(
            await previous.handle(Request(project: "", service: "", command: .health)).stdout.contains(
                "Pending disk removal"
            )
        )
        try await previous.shutdown()

        let daemon = Daemon(home: home, runtime: runtime, catalog: await previous.catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        let reconciliation = Daemon.Reconciliation.project("demo")
        #expect(await daemon.reconcile(reconciliation).code != 0)
        #expect(fm.fileExists(atPath: directory.path))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(await daemon.handle(request(.health)).stdout.contains("Pending disk removal"))
        #expect(fm.fileExists(atPath: directory.path))
        #expect(await daemon.handle(down).code == 0)
        #expect(await daemon.reconcile(reconciliation).code == 0)
        #expect(!fm.fileExists(atPath: directory.path))
        #expect(await daemon.handle(down).code == 0)
        #expect(
            await daemon.handle(Request(project: "", service: "", command: .health)).stdout.contains(
                "pending operations 0"
            )
        )
        #expect(await runtime.launches == 1)
        try await daemon.shutdown()
    }

}
