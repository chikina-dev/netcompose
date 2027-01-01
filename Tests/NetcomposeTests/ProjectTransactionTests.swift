import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Networking
import SQLite3
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

struct ProjectTransactionTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let owner = Owner(project: "demo", service: "server")
    private let lan = NetworkConfig(name: "lan", subnet: "172.24.7.0/24")
    private let runtime = FakeRuntime()

    private var change: NetworkChange {
        NetworkChange(project: owner.project, requests: [owner: [Attachment(lan)]])
    }

    @Test func conflictingCommitEvidenceCannotCauseAbort() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let request = try files.begin(change, deleting: [:], declaration: nil)
        let network = runtime.networks
        try await network.perform(.prepare(request))
        let before = try await network.perform(.inspect)

        await #expect(throws: UnknownDecision.self) {
            try await Reconciler.reconcile(
                project: owner.project,
                snapshot: before,
                storage: files,
                networks: network,
                expectedCommit: request.id
            )
        }
        let after = try await network.perform(.inspect)
        #expect(after.transactions == before.transactions)
        #expect(after.leases == before.leases)
    }

    @Test func staleCompletionCannotConsumeAnotherGuestsPermit() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var lifecycle = ControllerLifecycle(.absent)
        try lifecycle.beginCreation()
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let spec = Spec(image: "test", command: ["run"])
        let disk = try await files.prepareDisk(runtime.resolve(spec), using: runtime)
        try lifecycle.created(disk)
        let binding = offlineBinding(owner: owner)
        let id = binding.id
        let permit = try lifecycle.reserve(id)
        var unrelated = State.stopped
        let stale = try Lifecycle.reserveLaunch(from: &unrelated, id: UUID())
        do {
            _ = try lifecycle.dispatch(stale, binding: binding)
            Issue.record("Stale reservation accepted")
        } catch is Problem {}
        #expect(lifecycle.phaseKind == .reserved)
        let dispatch = try lifecycle.dispatch(permit, binding: binding)
        let container = dispatch.generation.container
        let machine = ContainerRuntime(container: container, factory: runtime, clock: ContinuousClock())

        var other = ControllerLifecycle(.available(try #require(try files.load())))
        let previous = offlineBinding(owner: owner)
        let unrelatedPermit = try other.reserve(previous.id)
        let (old, _) = try await machine.start(
            other.dispatch(unrelatedPermit, binding: previous),
            binding: previous
        )
        let staleStop = try await old.retire()
        let (current, _) = try await machine.start(dispatch, binding: binding)
        let vm = try #require(await runtime.current)
        do {
            try lifecycle.accept(old)
            Issue.record("Stale completion accepted")
        } catch is Problem {}
        #expect(lifecycle.phaseKind == .launching)
        try lifecycle.accept(current)
        do {
            try lifecycle.retire(staleStop)
            Issue.record("Stale stop accepted")
        } catch is Problem {}
        await #expect(throws: Problem.self) { _ = try await old.retire() }
        await #expect(throws: Problem.self) { _ = try await old.execute(["true"], mode: .detached) }
        #expect(await vm.code == nil)
        let stopping = try lifecycle.beginStop()
        await vm.rejectStop(true)
        await #expect(throws: Problem.self) { _ = try await stopping.retire() }
        lifecycle.fail()
        #expect(lifecycle.resident?.id == id)
        await vm.rejectStop(false)
        let receipt = try await stopping.retire()
        try lifecycle.retire(receipt)
        #expect(lifecycle.state == .stopped)
        #expect(lifecycle.resident == nil)
    }

    @Test func repeatedDecisionsPreserveGenerations() async throws {
        let service: any NetworkService = runtime.networks
        let change = change
        let first = try await service.perform(.prepare(change))
        let retry = try await service.perform(.prepare(change))
        let lease = try #require(first.leases[owner])
        let binding = NetworkBinding(lease)
        #expect(first.leases == retry.leases)
        let conflict = NetworkChange(id: change.id, project: owner.project, requests: [:])
        await #expect(throws: Problem.self) { try await service.perform(.prepare(conflict)) }
        await #expect(throws: Problem.self) { try await service.perform(.activate(binding)) }

        try await service.perform(.attach(binding))
        let joined = try await service.perform(.activate(binding))
        #expect(joined.names[owner]?[owner.service] == lease.links.first?.ip)
        #expect(try await service.perform(.activate(binding)).sequence == joined.sequence)
        await #expect(throws: Problem.self) { try await service.perform(.abort(change.id)) }
        try await service.perform(.commit(change.id))
        try await service.perform(.commit(change.id))
        await #expect(throws: Problem.self) { try await service.perform(.abort(change.id)) }

        try await service.perform(.detach(binding))
        let restarted = NetworkBinding(lease)
        try await service.perform(.attach(restarted))
        try await service.perform(.activate(restarted))
        await #expect(throws: Problem.self) { try await service.perform(.detach(binding)) }
        await #expect(throws: Problem.self) { try await service.perform(.activate(binding)) }
        #expect(try await service.perform(.inspect).isActive(restarted))
        try await service.perform(.detach(restarted))
        try await service.perform(.release(lease))
        let next = try await service.perform(.prepare(self.change))
        let replacement = try #require(next.leases[owner])
        #expect(replacement.links.first?.id != lease.links.first?.id)
        #expect(replacement.links.first?.generation != lease.links.first?.generation)
        #expect(replacement.links.first?.mac == lease.links.first?.mac)
        try await service.perform(.release(lease))
        #expect(try await service.perform(.inspect).leases[owner] == replacement)
        await #expect(throws: Problem.self) { try await service.perform(.attach(binding)) }
    }

    @Test func storageRefusesDeletionWithoutStopEvidence() async throws {
        try await RecordedScenario.incident(.missingStopEvidence).verify()
    }

    func runStopProof(trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let controller = try Controller(files: files, runtime: runtime)
        try await controller.apply(.up, spec: Spec(image: "app", command: ["run"]))
        let record = try #require(try files.load())
        let removal = NetworkChange(project: owner.project, requests: [:])
        let request = try files.begin(
            removal,
            deleting: [owner.service: record.id],
            declaration: nil
        )
        trace.mark("decide")
        try #require(throws: Problem.self) {
            try files.decide(request.id, activating: [], leases: [:], declaration: nil)
        }
        trace.check("record retained", expected: true, actual: try files.load() == record)
        trace.check("undecided", expected: true, actual: try files.pendingOperation()?.committed == false)
        try await controller.shutdown()
    }

    @Test func noDiskIsRemovedWhileOneStopIsUnconfirmed() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = Workspace(
            project: owner.project,
            home: home,
            runtime: runtime,
            launches: LaunchScope()
        )
        let spec = Spec(image: "app", command: ["run"], networks: [Attachment(lan)])
        _ = try await workspace.run(.up, specs: ["a": spec], selected: [])
        let first = try #require(await runtime.current)
        _ = try await workspace.run(.up, specs: ["a": spec, "b": spec], selected: [])
        let second = try #require(await runtime.current)

        await first.rejectStop(true)
        await #expect(throws: Problem.self) { try await workspace.run(.down, selected: []) }
        #expect(await second.code == 0)
        #expect(try ContainerFiles.existing(in: home).map(\.service) == ["a", "b"])
        #expect(try await runtime.networks.perform(.inspect).leases.count == 2)
        await first.rejectStop(false)
        _ = try await workspace.run(.down, selected: [])
        #expect(try ContainerFiles.existing(in: home).isEmpty)
    }

    @Test func configurationIsImmutableAndRecreationGetsNewIdentity() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let controller = try Controller(files: files, runtime: runtime)
        let spec = Spec(image: "app", command: ["run"], environment: ["SECRET": "never-in-db"])
        try await controller.apply(.up, spec: spec)
        let first = try files.directory
        let config = first.appendingPathComponent("config.json")
        let data = try Data(contentsOf: config)

        try await controller.apply(.stop)
        #expect(try Data(contentsOf: config) == data)
        #expect(!String(decoding: data, as: UTF8.self).contains("manuallyStopped"))
        let database = try Data(contentsOf: home.appendingPathComponent("metadata.db"))
        #expect(!String(decoding: database, as: UTF8.self).contains("never-in-db"))
        try await controller.apply(.down)
        await #expect(throws: Problem.self) { try await controller.apply(.up, spec: spec) }
        let replacement = try Controller(files: files, runtime: runtime)
        try await replacement.apply(.up, spec: spec)
        #expect(try files.directory != first)
        try await replacement.apply(.down)
    }

    @Test func onlyFullDownRetiresTheProject() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let project = Workspace(project: owner.project, home: home, runtime: runtime, launches: LaunchScope())
        let spec = Spec(image: "app", command: ["run"], networks: [Attachment(lan)])
        let services = [owner.service: spec]
        let networks = runtime.networks
        _ = try await project.run(.up, specs: services, selected: [])
        let initial = try #require(try await networks.perform(.inspect).declarations[owner.project])
        _ = try await project.run(.restart, selected: [])
        #expect(try await networks.perform(.inspect).declarations[owner.project] == initial)

        _ = try await project.run(.down, selected: [owner.service])
        _ = try await project.run(.up, specs: services, selected: [])
        let retained = try #require(try await networks.perform(.inspect).declarations[owner.project])
        #expect(initial.id == retained.id)
        #expect(initial.revision < retained.revision)

        _ = try await project.run(.down, selected: [])
        #expect(try ContainerFiles.projects(in: home).isEmpty)
        _ = try await project.run(.up, specs: services, selected: [])
        let next = try #require(try await networks.perform(.inspect).declarations[owner.project])
        #expect(next.id != initial.id)
        _ = try await project.run(.down, selected: [])
    }

    @Test func missingIndexQuarantinesStorageInsteadOfRecreatingIt() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let controller = try Controller(files: files, runtime: runtime)
        try await controller.apply(.up, spec: Spec(image: "app", command: ["run"]))
        _ = try await controller.exec(["write", "keep"])
        try await controller.apply(.stop)
        let original = try files.directory
        try fm.moveItem(
            at: home.appendingPathComponent("metadata.db"),
            to: home.appendingPathComponent("held.db")
        )

        let projects = try StartupCleanup.run(in: home)
        let isolated = try #require(projects[owner.project])
        #expect(throws: Problem.self) { try isolated.get() }
        #expect(throws: Problem.self) { try Controller(files: files, runtime: runtime) }
        #expect(try Data(contentsOf: original.appendingPathComponent("rootfs.ext4")) == Data("keep".utf8))
        #expect(try fm.contentsOfDirectory(atPath: original.deletingLastPathComponent().path).count == 1)
    }

    @Test func failedIndexInsertNeverPublishesAnUnownedDisk() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let controller = try Controller(files: files, runtime: runtime)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(home.appendingPathComponent("metadata.db").path, &db) == SQLITE_OK)
        let sql = """
            CREATE TRIGGER blockPublish BEFORE INSERT ON records WHEN NEW.namespace LIKE 'containers/%'
            BEGIN SELECT RAISE(ABORT, 'write failed'); END
            """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let spec = Spec(image: "app", command: ["run"])
        await #expect(throws: Problem.self) { try await controller.apply(.up, spec: spec) }
        try #require(sqlite3_exec(db, "DROP TRIGGER blockPublish", nil, nil, nil) == SQLITE_OK)
        let folder = home.appendingPathComponent("containers")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        try await controller.apply(.up, spec: spec)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        try await controller.apply(.down)
    }

    @Test func indexedCreationResumesBeforeStagingCleanup() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        let pending = try await files.prepare(boot, runtime: runtime)
        let stage = home.appendingPathComponent("containers/.creating-\(pending.id)")
        try FileManager.default.moveItem(at: files.directory, to: stage)
        try StartupCleanup.run(in: home)
        #expect(try files.load() == pending)
    }

    @Test func transactionRollsBackAllKeys() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let db = Database(home: home)
        let key = Key<ProjectID>("transaction-test", "demo")
        let original = ProjectID()
        try db.update { try $0.put(key, original) }
        #expect(throws: Problem.self) {
            try db.update { records in
                try records.put(key, ProjectID())
                try records.put(Key("other", "value"), "changed")
                throw Problem("injected")
            }
        }
        #expect(try db.read { try $0.get(key) } == original)
        #expect(try db.read { try $0.keys("other") }.isEmpty)
    }


    @Test(arguments: [false, true])
    func migrationRestartsWithOriginalDataAndPreservesUnknownFiles(invalid: Bool) async throws {
        try await RecordedScenario.incident(invalid ? .invalidMigration : .migrationResume).verify()
    }

    func runMigration(invalid: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let old = files.parent.appendingPathComponent(owner.service)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let source = old.appendingPathComponent("config.json")
        let disk = old.appendingPathComponent("rootfs.ext4")
        let unknown = old.appendingPathComponent("unrelated")
        let boot = BootConfig(spec: Spec(image: "app", command: ["test"]), digest: "sha", arguments: ["test"])
        let legacy: [String: Any] = [
            "project": owner.project, "service": owner.service, "manuallyStopped": true, "version": 2,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(boot)),
        ]
        let config = try JSONSerialization.data(withJSONObject: legacy)
        try (invalid ? Data("bad".utf8) : config).write(to: source)
        try Data("original".utf8).write(to: disk)
        try Data("keep".utf8).write(to: unknown)
        let migration = try Migration(home: home, project: owner.project)
        if invalid {
            trace.mark("invalid")
            try #require(throws: (any Error).self) { try migration.run() }
            trace.check(
                "source intact",
                expected: true,
                actual: try Data(contentsOf: disk) == Data("original".utf8)
            )
            trace.check("unpublished", expected: true, actual: try ContainerFiles.existing(in: home).isEmpty)
            return
        }
        trace.mark("switch")

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old.path)
        try #require(throws: (any Error).self) { try migration.run() }
        let identity = try #require(try files.load()?.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path)
        let target = try files.directory.appendingPathComponent("rootfs.ext4")
        let handle = try FileHandle(forWritingTo: target)
        for bytes in [Data(), Data("modified".utf8)] {
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: bytes)
            try #require(throws: Problem.self) { try migration.run() }
            try #require(try Data(contentsOf: disk) == Data("original".utf8))
            try #require(try Data(contentsOf: source) == config)
        }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("original".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old.path)
        for _ in 0..<3 {
            let automatic = try Migration(home: home, project: owner.project)
            try #require(throws: (any Error).self) { try automatic.run(automatic: true) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path)
        trace.mark("exhausted")
        try #require(throws: Problem.self) { try migration.run(automatic: true) }
        trace.check(
            "source intact",
            expected: true,
            actual: try Data(contentsOf: disk) == Data("original".utf8)
        )

        let fixture = RecoveryContractTests()
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: try await fixture.makeCatalog(in: home),
            clock: ManualClock(deliverAlarms: false)
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(throws: Problem.self) { try LocalStorage(home: home).discover(project: owner.project) }
        for scan in [InventoryScan.memory, .durable] {
            for key in await daemon.discoverWork(scan) { _ = await daemon.review(key) }
        }
        try #require(try Data(contentsOf: disk) == Data("original".utf8))
        trace.mark("recover")
        let output = await daemon.handle(fixture.request(.project(.start, nil, [owner.service])))
        try #require(output.code == 0, "\(output.stderr)")
        try #require(try files.load()?.id == identity)
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, [owner.service])))
        try #require(stop.code == 0)
        try await daemon.shutdown()
        let saved = try #require(try files.load())
        trace.check("identity", expected: true, actual: saved.id == identity)
        trace.check("manual stop", expected: true, actual: saved.manuallyStopped)
        trace.check("boot", expected: true, actual: saved.boot == boot)
        trace.check("disk", expected: true, actual: try Data(contentsOf: target) == Data("original".utf8))
        trace.check("removed", expected: true, actual: !FileManager.default.fileExists(atPath: disk.path))
        trace.check("unrelated", expected: true, actual: try Data(contentsOf: unknown) == Data("keep".utf8))
    }

    @Test(arguments: [false, true])
    func wrongProjectReceiptCannotConfirmCommit(recovering: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/admission/receiptOwner/\(recovering)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let request = try files.begin(change, deleting: [:], declaration: nil)
        let service = DroppedReply(manager: runtime.networks, count: 0, substituteOwner: true)
        let prepared = try await service.perform(.prepare(request))
        try files.decide(request.id, activating: [], leases: prepared.leases, declaration: nil)
        var changed = try files.committedChange(request.id)
        changed.instance = InstanceID()
        try #require(throws: UnknownDecision.self) {
            try files.reserveDecision(
                DecisionAttempt(
                    id: request.id,
                    subject: .candidate(changed),
                    dispatch: NetworkDispatch(automatic: true, clock: ContinuousClock())
                )
            )
        }
        try #require(try files.pendingOperation()?.decisionAttempts == nil)
        if recovering {
            let snapshot = try await service.perform(.inspect)
            await #expect(throws: Problem.self) {
                try await Reconciler.reconcile(
                    project: self.owner.project,
                    snapshot: snapshot,
                    storage: files,
                    networks: service,
                    expectedCommit: request.id
                )
            }
        } else {
            await #expect(throws: RecoveryPending.self) {
                try await Reconciler.commit(request, storage: files, networks: service)
            }
        }
        try #require(await service.commits == 1)
        try #require(try files.pendingOperation()?.change.id == request.id)
        try #require(try files.pendingOperation()?.committed == true)
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func lostCommitReplyCannotChangeTheDecision(loseBoth: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)
        let request = try files.begin(change, deleting: [:], declaration: nil)
        let service = DroppedReply(manager: runtime.networks, count: loseBoth ? 2 : 1)
        let prepared = try await service.perform(.prepare(request))
        try files.decide(request.id, activating: [], leases: prepared.leases, declaration: nil)
        if loseBoth {
            await #expect(throws: RecoveryPending.self) {
                try await Reconciler.commit(request, storage: files, networks: service)
            }
            #expect(await service.commits == 1)
            #expect(try ContainerFiles.pending(in: home)[owner.project]?.committed == true)
            await #expect(throws: RecoveryPending.self) {
                try await Reconciler.cancel(
                    WithdrawalSettlement(untracked: request.id),
                    storage: files,
                    networks: service
                )
            }
        }
        if loseBoth {
            await #expect(throws: RecoveryPending.self) {
                try await Reconciler.commit(request, storage: files, networks: service)
            }
            #expect(await service.commits == 1)
        }
        try await Reconciler.commit(
            request,
            storage: files,
            networks: service,
            budget: loseBoth ? RestorationBudget(explicit: request.project) : .automatic
        )
        let current = try await service.perform(.inspect)
        #expect(current.leases == prepared.leases)
        #expect(try ContainerFiles.pending(in: home).isEmpty)
        #expect(await service.aborts == 0)
        #expect(await service.commits == (loseBoth ? 2 : 1))
    }

    @Test func restorationPrefersPreviousAddressesUntilTheyAreReserved() async throws {
        let server = Spec(image: "app", command: ["sleep"], networks: [Attachment(lan)])
        let project = ProjectSpec(name: owner.project, services: [owner.service: server])
        let prior = Link(
            generation: Generation(),
            network: lan.name,
            guest: "eth0",
            ip: "172.24.7.41",
            mac: "02:00:00:00:01:00",
            gateway: "172.24.7.1",
            prefix: 24
        )
        let service: any NetworkService = runtime.networks
        func restored(_ reservations: [String: NetworkReservations]) async throws -> Lease {
            let requests = RestorationRequest.requests(
                [project],
                reservations: reservations,
                previous: [owner: [prior]]
            )
            let state = try await service.perform(.restore(requests))
            return try #require(state.leases[owner])
        }
        let lease = try await restored([:])
        #expect(lease.links.first?.ip == prior.ip)
        try await service.perform(.release(lease))

        let fixed = Spec(image: "app", command: [], networks: [Attachment(lan, ip: prior.ip)])
        let next = try await restored([owner.project: NetworkReservations(["reserved": fixed])])
        #expect(next.links.first?.ip == "172.24.7.2")
    }

    @Test func seededLeaseOperationsNeverFreeAReplacement() async throws {
        var seed: UInt64 = 0x2ae1
        var history = [String]()
        var live = [Owner: Lease]()
        var retired = [Lease]()
        let service: any NetworkService = runtime.networks
        for _ in 0..<96 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let owner = Owner(project: "test", service: "vm-\((seed >> 32) % 8)")
            let operation = (seed >> 16) % 4
            history.append("\(operation):\(owner.service)")
            switch operation {
            case 0:
                if let prior = live.removeValue(forKey: owner) {
                    try await service.perform(.release(prior))
                    retired.append(prior)
                }
            case 1:
                if let old = retired.last { try await service.perform(.release(old)) }
            default:
                let request = NetworkChange(project: "test", requests: [owner: [Attachment(lan)]])
                let result = try await service.perform(.prepare(request))
                if operation == 2 {
                    try await service.perform(.commit(request.id))
                    live[owner] = result.leases[owner]
                } else {
                    try await service.perform(.abort(request.id))
                }
            }
            let snapshot = try await service.perform(.inspect)
            let links = snapshot.leases.values.flatMap(\.links)
            #expect(snapshot.leases == live, "seed 0x2ae1: \(history)")
            #expect(Set(links.map(\.mac)).count == links.count, "seed 0x2ae1: \(history)")
            #expect(Set(links.map(\.ip)).count == links.count, "seed 0x2ae1: \(history)")
        }
    }
}

private actor DroppedReply: NetworkService {
    let manager: NetworkManager
    private var remaining: Int
    private(set) var commits = 0
    private(set) var aborts = 0

    private let substituteOwner: Bool

    init(manager: NetworkManager, count: Int, substituteOwner: Bool = false) {
        self.substituteOwner = substituteOwner
        self.manager = manager
        remaining = count
    }

    @discardableResult
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .abort = command { aborts += 1 }
        if case .commit = command { commits += 1 }
        var response = try await manager.perform(command)
        if case .commit(let id) = command, substituteOwner, let receipt = response.receipts[id] {
            response.receipts[id] = NetworkReceipt(
                project: receipt.project,
                projectID: ProjectID(),
                decision: .commit
            )
        }
        if case .commit = command, remaining > 0 {
            remaining -= 1
            throw Problem("Lost response")
        }
        return response
    }

    func readOnlySnapshot() async throws -> NetworkSnapshot {
        if remaining > 0 {
            remaining -= 1
            throw Problem("Lost confirmation")
        }
        return try await manager.perform(.inspect)
    }
}
