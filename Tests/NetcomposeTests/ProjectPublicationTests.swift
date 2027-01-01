import Darwin
import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Session
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

@Suite(.timeLimit(.minutes(1)))
struct ProjectPublicationTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func confirmationAloneCannotRetireACommittedActivation() async throws {
        let trial = try Evidence.Trial(["boundary/constructed/projectPublication/receipt"])
        defer { try? FileManager.default.removeItem(at: home) }
        let launch = try await LaunchFixture(home: home)
        try await launch.commit()
        await launch.hold()
        try await launch.adopt()
        let confirmation = try Reconciler.localCommit(launch.change, storage: launch.files)

        try #require(throws: Problem.self) { try launch.files.finish(confirmation.completion) }
        try #require(try launch.files.activationDecision(launch.id) == .committed)
        try #require(launch.gate.outcome == .pending)
        try await launch.publish()
        try #require(launch.gate.isPublished)
        try launch.files.finish(confirmation.completion)
        try #require(try launch.files.pendingOperations().isEmpty)
        try await launch.app.shutdown()
        try trial.finish(.passed)
    }

}


extension LifecycleRegressionTests {
    enum ReceiptFault: String, CaseIterable, Sendable {
        case missing, project, reason, source, role

        var mutation: String {
            switch self {
            case .missing:
                "DELETE FROM request_receipts WHERE request=NEW.request AND service=NEW.service;"
            case .project:
                "UPDATE launch_deliveries SET project_id='other' WHERE attempt=NEW.attempt;"
            case .reason:
                "UPDATE launch_deliveries SET reason='policy' WHERE attempt=NEW.attempt;"
            case .source:
                "UPDATE launch_deliveries SET source='other' WHERE attempt=NEW.attempt;"
            case .role:
                """
                UPDATE request_members SET demand='remove' WHERE request=NEW.request AND service=NEW.service;
                UPDATE request_receipts SET kind='removed',demand='remove',attempt=NULL
                    WHERE request=NEW.request AND service=NEW.service;
                """
            }
        }
    }

    @Test(arguments: ReceiptFault.allCases)
    func publicationRequiresStoredReceipt(_ fault: ReceiptFault) async throws {
        let trial = try Evidence.Trial(["boundary/executed/projectPublication/receipt/\(fault.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime, clock: ManualClock(deliverAlarms: false))
        let files = try app
        try files.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER alter_publication AFTER INSERT ON request_receipts
                WHEN NEW.kind='published' AND NEW.service='app' BEGIN
                    \(fault.mutation)
                END
                """
            )
        }

        let specs = [
            "db": fixture.offline, "app": Spec(image: fixture.image, command: ["run"], dependsOn: ["db"]),
        ]
        let response = await daemon.handle(fixture.request(.project(.up, specs, [])))
        let id = try #require(response.operationID)
        let candidate = try #require(try files.pendingOperation())
        try #require(response.code == 2 && candidate.committed)
        let gates = await runtime.gates
        try #require(gates.count == 2 && gates.allSatisfy { !$0.isPublished })
        try #require(try LocalStorage(home: home).result(id)?.code == 2)
        try files.db.read { rows in
            let attempts = try rows.select(
                "SELECT service,state FROM launch_deliveries WHERE candidate=? ORDER BY service",
                [candidate.change.id.description]
            )
            try #require(attempts == [["app", "started"], ["db", "started"]])
            try #require(try rows.select("SELECT 1 FROM operation_participants WHERE published=1").isEmpty)
            try #require(
                try rows.select("SELECT 1 FROM request_receipts WHERE request=?", [id.uuidString]).isEmpty
            )
        }

        let workspace = await daemon.workspace("demo")
        try await #require(throws: (any Error).self) {
            try await workspace.reconcile(
                runtime.networks.perform(.inspect),
                operations: files.pendingOperations()
            )
        }
        try #require(gates.allSatisfy { !$0.isPublished })
        try #require(try files.pendingOperation()?.change.id == candidate.change.id)
        try #require(try LocalStorage(home: home).result(id)?.code == 2)
        try files.db.update { try $0.execute("DROP TRIGGER alter_publication") }
        try await workspace.reconcile(
            runtime.networks.perform(.inspect),
            operations: files.pendingOperations()
        )
        try #require(gates.allSatisfy { $0.isPublished })
        try #require(await runtime.launchRequests == 2)
        let result = try #require(try LocalStorage(home: home).result(id))
        try #require(result.code == 0 && result.outcomes == ["db": .achieved, "app": .achieved])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    enum PublicationFault: String, CaseIterable, Sendable {
        case generation, index, role, checkpoint, write, reverted, missingOrigin
    }

    @Test(arguments: PublicationFault.allCases)
    func publicationRejectsPartialEvidence(_ fault: PublicationFault) async throws {
        let trial = try Evidence.Trial(["boundary/executed/projectPublication/repair/\(fault.rawValue)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = PublicationPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await fixture.setup(runtime, clock: ManualClock())
        let workspace = await daemon.workspace("demo")
        await peer.interrupt(.up, owner: fixture.owner)
        let specs = ["app": fixture.connected, "worker": fixture.offline]
        let response = await daemon.handle(fixture.request(.project(.up, specs, [])))
        try #require(response.code == 2)
        let binding = try #require(await peer.removed)
        try await peer.restore(binding)

        let files = try app
        let op = try #require(try files.pendingOperation())
        let intent = try #require(try files.db.read { try $0.get(files.index) })
        let generation = try #require(intent.launchGeneration)
        let gates = await runtime.gates
        try #require(gates.count == 2)
        try files.db.update { rows in
            switch fault {
            case .missingOrigin:
                let bytes = try #require(try rows.data(files.operation))
                var object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                var origin = try #require(object["intent"] as? [String: Any])
                origin["operation"] = nil
                object["intent"] = origin
                try rows.write(files.operation, JSONSerialization.data(withJSONObject: object))
            case .reverted:
                try rows.execute(
                    """
                    CREATE TRIGGER interrupt_publication AFTER UPDATE OF published ON operation_participants
                    WHEN NEW.service='worker' AND NEW.published=1 BEGIN
                      UPDATE operation_participants SET published=0
                      WHERE operation_id=NEW.operation_id AND service=NEW.service;
                    END
                    """
                )
            case .generation:
                var changed = intent
                changed.launchGeneration = UUID()
                try rows.put(files.index, changed)
            case .index:
                try rows.change(
                    "UPDATE operation_participants SET attempt=? WHERE service='app'",
                    [UUID().uuidString]
                )
            case .role:
                try rows.execute("UPDATE operation_participants SET role='member' WHERE service='app'")
            case .checkpoint:
                try rows.write(LogCheckpoint.key(intent.id), Data("invalid".utf8))
            case .write:
                try rows.execute(
                    """
                    CREATE TRIGGER interrupt_publication BEFORE UPDATE OF published ON operation_participants
                    WHEN OLD.service='worker' BEGIN SELECT RAISE(ABORT,'interrupted exposure'); END
                    """
                )
            }
        }
        try await #require(throws: (any Error).self) {
            try await workspace.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        }
        try #require(gates.allSatisfy { !$0.isPublished })
        try #require(await runtime.launchRequests == 2)
        try #require(
            try files.db.read {
                try $0.select("SELECT service FROM operation_participants WHERE published=1").isEmpty
            }
        )

        try files.db.update { rows in
            switch fault {
            case .generation: try rows.put(files.index, intent)
            case .index:
                try rows.change(
                    "UPDATE operation_participants SET attempt=? WHERE service='app'",
                    [generation.uuidString]
                )
            case .role:
                try rows.execute("UPDATE operation_participants SET role='create' WHERE service='app'")
            case .checkpoint: try rows.put(LogCheckpoint.key(intent.id), nil)
            case .missingOrigin: try rows.put(files.operation, op)
            case .write, .reverted: try rows.execute("DROP TRIGGER interrupt_publication")
            }
        }
        try #require(try files.pendingOperation()?.change.id == op.change.id)
        try await workspace.reconcile(peer.perform(.inspect), operations: files.pendingOperations())
        try #require(gates.allSatisfy { $0.isPublished })
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 2)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }


    @Test(arguments: [false, true])
    func publicationDisconnectBeforeBinding(clientFirst: Bool) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/projectPublication/attachment/clientFirst=\(clientFirst)"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let io = SessionIO { _, _ in }
        let session = try await daemon.beginStream(io, attached: true)
        let specs = ["app": fixture.offline, "worker": fixture.offline]
        let spec = ProjectSpec(name: "demo", services: specs)
        let (output, logs) = await daemon.foregroundLaunch(
            fixture.request(.foregroundUp(spec, selected: [], build: false))
        )
        let selection = try #require(logs)
        let identities = try #require(output.identities)

        if clientFirst { io.disconnect() }
        await daemon.beginShutdown()
        io.disconnect()
        let task = await daemon.observeAttachment(selection, identities: identities, io: io)
        try await task.value
        await daemon.endStream(session, io: io)
        try await daemon.shutdown()
        for name in specs.keys {
            let file = try ContainerFiles(home: home, project: "demo", service: name)
            try #require(try file.load()?.manuallyStopped == clientFirst)
            try #require(try file.interruptedStops().isEmpty)
        }
        try trial.finish(.passed)
    }
}


enum ProjectCrashCut: String, CaseIterable, Codable, Sendable {
    case preparing, committed, beforePublication, deleting
}


/// The child runs the real coordinator. Only the network adapter supplies
/// the cut, so no production checkpoint or parent task survives the exit.
actor ProjectCrashPeer: NetworkService {
    private let network: any NetworkService
    private let marker: URL
    private var cut: ProjectCrashCut?
    private var activated = 0

    init(_ marker: URL, endpoint: URL? = nil) {
        self.marker = marker
        network = SurvivingNetwork.connection(to: endpoint)
    }
    func arm(_ cut: ProjectCrashCut) { self.cut = cut }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .commit = command, let cut, cut == .committed || cut == .deleting {
            try terminateWriter(at: cut.rawValue, witness: marker)
        }
        let reply = try await network.perform(command)
        switch command {
        case .activate:
            activated += 1
            if activated == 2, cut == .preparing {
                try terminateWriter(at: ProjectCrashCut.preparing.rawValue, witness: marker)
            }
        case .commit where cut == .beforePublication:
            try terminateWriter(at: ProjectCrashCut.beforePublication.rawValue, witness: marker)
        default: break
        }
        return reply
    }
}


extension RecoveryContractTests {
    @Test(arguments: ProjectCrashCut.allCases, [false, true])
    func publicationAfterWriterDeath(_ cut: ProjectCrashCut, survives: Bool) async throws {
        let rule = "boundary/executed/projectPublication/crash/\(cut.rawValue)"
        let trial = try Evidence.Trial([survives ? rule + "/liveNetwork" : rule])
        let peer = survives ? SurvivingNetwork() : nil
        let endpoint = survives ? URL(fileURLWithPath: "/private/tmp/nc-\(UUID())") : nil
        let listener = try endpoint.flatMap { try peer?.serve(at: $0) }
        defer {
            listener?.close()
            if let endpoint { try? FileManager.default.removeItem(at: endpoint) }
        }
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let spec = connected
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [
                location = location as URL, spec = spec as Spec, cut = cut as ProjectCrashCut,
                endpoint = endpoint as URL?
            ] in
            let network = ProjectCrashPeer(location.appendingPathComponent("cut"), endpoint: endpoint)
            let runtime = FakeRuntime(networkService: network)
            let project = Workspace(
                project: "demo",
                home: location,
                runtime: runtime,
                launches: LaunchScope()
            )
            if cut != .deleting { await network.arm(cut) }
            _ = try await project.run(.up, specs: ["app": spec, "peer": spec], selected: [])
            if cut == .deleting {
                await network.arm(cut)
                _ = try await project.run(.down, selected: [])
            }
            throw Problem("Did not reach the requested interruption")
        }

        let witness = try String(contentsOf: location.appendingPathComponent("cut"), encoding: .utf8)
        try #require(witness == cut.rawValue)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let operation = try #require(try files.pendingOperation())
        try #require(operation.committed == (cut != .preparing))
        if cut == .deleting {
            try #require(Set(operation.deleting.keys) == ["app", "peer"])
        } else {
            let created = try #require(operation.creating)
            try #require(Set(created.keys) == ["app", "peer"])
        }
        let before = try await peer?.beginRecovery()
        if let before {
            try #require(before.leases.count == 2)
            if cut == .beforePublication {
                try #require(before.receipts[operation.change.id]?.decision == .commit)
            } else {
                try #require(before.transactions[operation.change.id] == "demo")
            }
        }
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock()
        let daemon = try await setup(runtime, clock: clock)
        if let peer, let before {
            try await peer.awaitReservedCommit(operation.change.id, on: daemon, clock: clock)
            try await peer.verifyRecovery(
                of: operation.change.id,
                from: before,
                committed: operation.committed
            )
        }
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 0)
        try #require(try await runtime.networkService.perform(.inspect).bindings.isEmpty)
        if cut == .preparing {
            let journal = RetirementJournal(home: home)
            let expected = try #require(operation.creating)
            let receipts = try journal.pending()
            try #require(Set(receipts.map(\.id)) == Set(expected.values))
            try #require(receipts.allSatisfy { $0.operation == operation.change.id })
            await daemon.startReconciliation()
            try await clock.waitForAlarm(in: .seconds(1))
            clock.advance(by: .seconds(1))
            try await LifecycleRegressionTests().waitFor("both disks reclaimed") {
                try journal.pending().isEmpty
            }
        }
        for name in ["app", "peer"] {
            let disk = try ContainerFiles(home: home, project: "demo", service: name)
            switch cut {
            case .preparing, .deleting:
                try #require(try disk.inspect().record == nil)
            case .committed, .beforePublication:
                try #require(try disk.load()?.id == operation.creating?[name])
                try #require(try await daemon.workspace("demo").existing(name).state == .stopped)
            }
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RecoveryContractTests {
    /// Admission, the network report, seven independent observations per
    /// participant, and the project decision. Lose all handles at every cut.
    @Test(.serialized, arguments: 0...16, [false, true])
    func replaceWriterAfterResourceWrite(_ cut: Int, survives: Bool) async throws {
        let rule = "boundary/executed/convergence/replaceWriter/\(cut)"
        let trial = try Evidence.Trial([survives ? rule + "/liveNetwork" : rule])
        let peer = survives ? SurvivingNetwork() : nil
        let endpoint = survives ? URL(fileURLWithPath: "/private/tmp/nc-\(UUID())") : nil
        let listener = try endpoint.flatMap { try peer?.serve(at: $0) }
        defer {
            listener?.close()
            if let endpoint { try? FileManager.default.removeItem(at: endpoint) }
        }
        defer { try? FileManager.default.removeItem(at: home) }
        let location = home
        let spec = survives ? connected : offline

        try await #require(processExitsWith: .signal(SIGKILL)) {
            [location = location as URL, spec = spec as Spec, cut = cut as Int, endpoint = endpoint as URL?]
            in
            let runtime = FakeRuntime(networkService: SurvivingNetwork.connection(to: endpoint))
            let members = try ["db", "app"].map { name in
                let files = try ContainerFiles(home: location, project: "demo", service: name)
                return try Controller(files: files, runtime: runtime)
            }
            let admitted = try await Controller.withMutations(members) { slots in
                var work = [Work]()
                for member in members {
                    guard
                        let change = try await member.memberDemand(
                            .up,
                            spec: spec,
                            using: slots.permit(for: member)
                        )
                    else { throw Problem("Missing target") }
                    work.append(change)
                }
                return try await ProjectResources.submit(work, networks: runtime.networkService)
            }
            guard case .project(let project) = admitted else { throw Problem("Missing candidate") }
            var inventory = try CandidateInventory(project)
            for _ in 0..<cut {
                guard let key = try await inventory.nextProposal() else {
                    throw Problem("Unexpected early decision")
                }
                try await inventory.apply(key)
            }
            try terminateWriter(at: String(cut), witness: location.appendingPathComponent("cut"))
        }

        let marker = try String(contentsOf: home.appendingPathComponent("cut"), encoding: .utf8)
        try #require(marker == String(cut))
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let operation = try #require(try files.pendingOperation())
        let snapshot = try files.candidate(operation.change.id)
        try #require(snapshot.committed == (cut == 16))
        try #require(snapshot.status.revision == UInt64(min(cut, 15)))

        let before = try await peer?.beginRecovery()
        if let before {
            // The first two writes declare one demand per VM. The third
            // accepts the batch. No provisional lease may precede that cut.
            let prepared = cut >= 3
            try #require(before.leases.count == (prepared ? 2 : 0))
            try #require((snapshot.status.prepared != nil) == prepared)
            if !prepared {
                try #require(snapshot.status.members.values.filter(\.allocationRequested).count == cut)
            }
            try #require(before.bindings.count == snapshot.status.members.values.filter(\.resident).count)
            try #require((before.transactions[operation.change.id] != nil) == prepared)
        }
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await setup(runtime, clock: ManualClock())
        if let peer, let before {
            try await peer.verifyRecovery(
                of: operation.change.id,
                from: before,
                committed: snapshot.committed
            )
        }
        try #require(try files.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == 0)
        for name in ["db", "app"] {
            let reopened = try ContainerFiles(home: home, project: "demo", service: name)
            let expected = cut == 16 ? operation.creating?[name] : nil
            try #require(try reopened.inspect().record?.id == expected)
        }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
