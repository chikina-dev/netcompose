import Darwin
import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Session
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

extension LifecycleRegressionTests {
    @Test func completedStopSurvivesLossOfTheManualFlag() async throws {
        let rule = "manualStopIntegrity"
        let trial = try Evidence.Trial(["boundary/executed/continuity/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let spec = Spec(image: fixture.image, command: ["run"], restart: .unlessStopped)
        try await send(.project(.up, ["app": spec], []), to: daemon)
        let files = try app
        let owner = try #require(try files.load()?.id)
        try await send(.project(.stop, nil, ["app"]), to: daemon)
        try #require(try files.load()?.manuallyStopped == true)
        try await send(.project(.start, nil, ["app"]), to: daemon)
        try #require(try files.load()?.manuallyStopped == false)
        try await daemon.shutdown()

        // A later accepted start supersedes the earlier stop across daemon replacement.
        let healthy = FakeRuntime()
        let restarted = try await fixture.setup(healthy)
        try #require(await healthy.launchRequests == 1)
        try #require(try files.load()?.id == owner)
        let stopped = try await send(.project(.stop, nil, ["app"]), to: restarted)
        let operation = try #require(stopped.operationID)
        try await restarted.shutdown()
        let store = LocalStorage(home: home)
        try #require(try store.result(operation)?.outcomes == ["app": .achieved])
        var intent = try #require(try files.db.read { try $0.get(files.index) })
        try #require(intent.id == owner && intent.manuallyStopped)
        intent.manuallyStopped = false
        try files.db.update { rows in
            try rows.put(files.index, intent)
        }

        let damaged = FakeRuntime()
        let next = try await fixture.setup(damaged)
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try #require(await damaged.launchRequests == 0)
        try #require(await next.isolated["demo"] != nil)
        try #require(throws: Problem.self) { try files.load() }
        let raw = try #require(try files.db.read { try $0.data(files.index) })
        try #require(try JSONDecoder().decode(Intent.self, from: raw) == intent)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingConfigurationDigestCannotAdmitAReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/configurationDigest"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let spec = Spec(image: fixture.image, command: ["run"], restart: .always)
        try await send(.project(.up, ["app": spec], []), to: daemon)
        try await daemon.shutdown()
        let files = try app
        let initial = try #require(try files.load())
        let path = try files.directory.appendingPathComponent("config.json")
        let original = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: path))
        try #require(initial.boot == original.boot)
        let replacement = Configuration(
            project: original.project,
            projectID: original.projectID,
            service: original.service,
            id: original.id,
            boot: BootConfig(spec: spec, digest: "changed", arguments: ["changed"])
        )
        try JSONEncoder().encode(replacement).write(to: path)
        try files.db.update { rows in
            let data = try #require(try rows.data(files.index))
            var intent = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            try #require(intent.removeValue(forKey: "configurationDigest") != nil)
            try rows.write(files.index, JSONSerialization.data(withJSONObject: intent))
        }

        let runtime = FakeRuntime()
        let next = try await fixture.setup(runtime)
        for key in await next.discoverWork(.durable) { _ = await next.review(key) }
        try #require(await runtime.launchRequests == 0)
        try #require(await next.isolated["demo"] != nil)
        try #require(throws: Problem.self) { try files.load() }
        let preserved = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: path))
        try #require(preserved == replacement)
        let saved = try #require(try files.db.read { try $0.data(files.index) })
        let intent = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        try #require(intent["configurationDigest"] == nil)
        try await next.shutdown()

        let legacy = MigrationCleanupTests()
        defer { try? FileManager.default.removeItem(at: legacy.home) }
        let migrated = try legacy.prepare()
        try StartupCleanup.run(in: legacy.home)
        let record = try #require(try migrated.load())
        try #require(record.boot.arguments == ["run"] && record.manuallyStopped)
        let restored = try #require(try migrated.db.read { try $0.get(migrated.index) })
        let configuration = try migrated.directory.appendingPathComponent("config.json")
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: configuration))
        try #require(try restored.configurationDigest == config.digest())
        try trial.finish(.passed)
    }

    @Test func foregroundCompletionRequiresThePublishedIdentities() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/foregroundIdentity"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let project = ProjectSpec(
            name: "demo",
            services: ["app": fixture.offline, "worker": fixture.offline]
        )
        let request = fixture.request(.foregroundUp(project, selected: [], build: false))
        let (publication, selection) = await daemon.foregroundLaunch(request)
        let id = try #require(publication.operationID)
        let identities = try #require(publication.identities)
        let logs = try #require(selection)
        let appID = try #require(identities["app"])
        let workerID = try #require(identities["worker"])
        try #require(appID != workerID)
        let other = ["app": UUID(), "worker": workerID]
        let wrong = Output(
            code: publication.code,
            stdout: publication.stdout,
            stderr: publication.stderr,
            identities: other,
            operationID: id
        )
        let store = LocalStorage(home: home)
        try store.verifyForegroundPublication(id, identities: identities)
        try #require(throws: Problem.self) { try store.verifyForegroundPublication(id, identities: other) }
        try #require(throws: Problem.self) {
            try store.verifyForegroundPublication(id, identities: ["app": workerID, "worker": appID])
        }
        try await #require(throws: Problem.self) {
            try await daemon.finishForeground(wrong, failure: "lost")
        }
        try #require(try store.result(id) == nil)

        let io = SessionIO { _, _ in }
        let stream = try await daemon.beginStream(io, attached: true)
        let handoff = await daemon.observeAttachment(logs, identities: identities, io: io)
        io.disconnect()
        try await handoff.value
        await daemon.endStream(stream, io: io)
        try await #require(throws: Problem.self) { try await daemon.finishForeground(wrong) }
        try #require(try store.result(id) == nil)
        try #require(try await daemon.finishForeground(publication) == 0)
        let confirmed = try #require(try LocalStorage(home: home).result(id))
        try #require(confirmed.code == 0 && confirmed.identities == identities)
        try #require(confirmed.outcomes == ["app": .achieved, "worker": .achieved])
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}


extension RetirementJournalTests {
    @Test func purgeRechecksEveryFileAfterTheJournalObservation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/purgeIdentity"])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let controller = try Controller(files: files, runtime: FakeRuntime())
        try await controller.apply(.up, spec: Spec(image: "app", command: ["run"]))
        try await controller.apply(.stop)
        for name in ["stdout.log", "stderr.log"] {
            try Data(name.utf8).write(to: files.directory.appendingPathComponent(name))
        }
        let owner = try #require(try files.load()?.id)
        let change = NetworkChange(project: files.project, requests: [:])
        _ = try files.begin(change, deleting: ["app": owner], declaration: nil)
        let stopped = try await controller.stoppedTarget(for: change.id)
        try files.decide(change.id, stopped: [stopped], activating: [], leases: [:], declaration: nil)
        try files.simulateCompletion(change.id)
        let journal = RetirementJournal(home: home)
        let entry = try #require(try journal.pending().first)
        let receipt = try journal.move(entry)
        let folder = files.root.appendingPathComponent(".deleting-\(owner)")
        for name in ["config.json", "stdout.log", "stderr.log"] {
            try #require(try journal.observe(receipt) == .retired)
            let decision = DeletionDecision(receipt)
            let disk = try decision.resume(in: files.root)
            let target = folder.appendingPathComponent(name)
            let original = home.appendingPathComponent(name)
            let prior = try FileIdentity(target, type: S_IFREG)
            let bytes = try Data(contentsOf: target)
            try manager.moveItem(at: target, to: original)
            try bytes.write(to: target)
            let replacement = try FileIdentity(target, type: S_IFREG)
            try #require(replacement != prior)
            do {
                _ = try disk.purge(matching: receipt)
                Issue.record("Purged replacement \(name)")
            } catch is Problem {}
            try #require(try FileIdentity(target, type: S_IFREG) == replacement)
            try #require(try Data(contentsOf: target) == bytes)
            try #require(try files.db.read { try $0.get(receipt.key) } == receipt)
            try manager.removeItem(at: target)
            try manager.moveItem(at: original, to: target)
        }
        try journal.purge(receipt, automatic: true)
        try #require(try journal.pending().isEmpty)
        try #require(try !ContainerFiles.isDirectory(folder))
        try trial.finish(.passed)
    }
}
