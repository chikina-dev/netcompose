import Domain
import Foundation
import LocalAPI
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

@Suite(.timeLimit(.minutes(1)))
struct ForegroundTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let runtime = FakeRuntime()
    private let spec = Spec(image: "docker.io/library/demo:1", command: ["run"])

    private struct PausedBuilder: Builder {
        let started = AsyncStream<Void>.makeStream()
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            started.continuation.finish()
            try await Task.sleep(for: .seconds(15))
            Issue.record("Disconnected build was not cancelled")
        }
    }

    private func setup(builder: PausedBuilder = PausedBuilder()) async throws -> Daemon {
        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: builder)
        let descriptor = Descriptor(
            mediaType: MediaTypes.index,
            digest: "sha256:" + String(repeating: "a", count: 64),
            size: 100
        )
        try await catalog.store.create(description: .init(reference: spec.image, descriptor: descriptor))
        let daemon = Daemon(home: home, runtime: runtime, catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        return daemon
    }

    private func foreground(_ names: [String], build: Bool = false) -> Request {
        let services = Dictionary(uniqueKeysWithValues: names.map { ($0, spec) })
        let recipe = BuildRecipe(context: "/src", dockerfile: "/src/Dockerfile")
        let definition = ProjectSpec(
            name: "demo",
            services: services,
            sources: build ? ["app": ImageSource(build: recipe)] : [:]
        )
        return Request(
            project: "demo",
            service: "",
            command: .foregroundUp(definition, selected: [], build: build)
        )
    }


    @Test func foregroundPublicationRequiresAnAttachedReply() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/foreground/replyOwner"])
        let daemon = try await setup()
        let input = foreground(["app"])
        let result = await daemon.endpoint.submit(input, nil)
        try #require(result.code == 1 && result.operationID == nil)
        try #require(await runtime.launchRequests == 0)
        try #require(try ContainerFiles.existing(in: home).isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func scanCannotReleaseImagesDuringAnExistingServicesBuild() async throws {
        let trial = try Evidence.Trial(["boundary/executed/catalog/activeReader"])
        defer { try? FileManager.default.removeItem(at: home) }
        let builder = PausedBuilder()
        let daemon = try await setup(builder: builder)
        let initial = Request(project: "demo", service: "app", command: .lifecycle(.up, spec))
        try #require(await daemon.handle(initial).code == 0)

        let request = foreground(["app"], build: true)
        let io = SessionIO { _, _ in }
        let task = Task { await daemon.endpoint.streams.stream(request, io: io) }
        for await _ in builder.started.stream {}

        defer { io.disconnect() }
        let reader = try #require(await daemon.imageReader)
        let work = await daemon.discoverWork(.memory)
        try #require(work.contains(.submission(reader)))
        for key in work {
            if case .submission = key { _ = await daemon.review(key) }
        }
        try #require(await daemon.imageReader == reader)
        try #require(await daemon.isBusy(.images))

        io.disconnect()
        try #require(await task.value != 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func disconnectDuringBuildLeavesNoContainers() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let builder = PausedBuilder()
        let daemon = try await setup(builder: builder)
        let io = SessionIO { _, _ in }
        let request = foreground(["app"], build: true)
        let task = Task { await daemon.endpoint.streams.stream(request, io: io) }
        for await _ in builder.started.stream {}
        io.disconnect()
        #expect(await task.value != 0)
        #expect(await runtime.launches == 0)
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        try await daemon.shutdown()
    }


    @Test func disconnectedWaiterDoesNotBlockStopBehindAnotherBuild() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let builder = PausedBuilder()
        let daemon = try await setup(builder: builder)
        let resident = Request(project: "demo", service: "resident", command: .lifecycle(.up, spec))
        #expect(await daemon.handle(resident).code == 0)

        let other = ProjectSpec(
            name: "other",
            services: ["build": spec],
            sources: [
                "build": ImageSource(build: BuildRecipe(context: "/src", dockerfile: "/src/Dockerfile"))
            ]
        )
        let build = Request(
            project: "other",
            service: "",
            command: .prepareImages(other, .build(noCache: false), selected: [])
        )
        let busy = Task { await daemon.handle(build) }
        for await _ in builder.started.stream {}

        let io = SessionIO { _, _ in }
        let request = foreground(["app", "resident"])
        let waiter = Task { await daemon.endpoint.streams.stream(request, io: io) }
        let limit = ContinuousClock.now + .seconds(10)
        while await !daemon.isBusy(.project("demo")) {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        io.disconnect()
        #expect(await waiter.value != 0)
        let stop = Request(project: "demo", service: "", command: .project(.stop, nil, []))
        #expect(await daemon.handle(stop).stdout.contains("resident stopped"))
        #expect(await daemon.isBusy(.images))
        #expect(await runtime.launches == 1)

        busy.cancel()
        _ = await busy.value
        try await daemon.shutdown()
    }


    @Test func disconnectBeforeCommitOnlyUndoesThisLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let resident = Request(project: "demo", service: "resident", command: .lifecycle(.up, spec))
        #expect(await daemon.handle(resident).code == 0)
        let existing = try #require(await runtime.current)

        await runtime.pauseNextLaunch(after: 1)
        let request = foreground(["app", "resident", "worker"])
        let io = SessionIO { _, _ in }
        let task = Task { await daemon.endpoint.streams.stream(request, io: io) }
        try await runtime.waitForLaunch()
        let app = try #require(await runtime.current)
        io.disconnect()
        await runtime.resumeLaunch()

        #expect(await task.value != 0)
        #expect(await app.code == 0)
        #expect(await existing.code == nil)
        #expect(try ContainerFiles.existing(in: home).map(\.service) == ["resident"])
        #expect(await daemon.handle(resident).code == 0)
        #expect(await runtime.launches == 2)
        try await daemon.shutdown()
    }


    @Test(arguments: [false, true])
    func foregroundResultRemainsOpenUntilDeliveryFailsOrCompletes(failed: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/foregroundResult/failure=\(failed)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let (initial, selection) = await daemon.foregroundLaunch(foreground(["app"]))
        let id = try #require(initial.operationID)
        let logs = try #require(selection)
        let identities = try #require(initial.identities)

        try await daemon.reviewResult(id)
        try #require(await daemon.observeResult(id).code == 2)
        try #require(try LocalStorage(home: home).unfinishedRequests().contains(id))
        try await #require(throws: Problem.self) { try await daemon.finishForeground(initial) }
        let io = SessionIO { _, _ in }
        let session = try await daemon.beginStream(io, attached: true)
        let handoff = await daemon.observeAttachment(logs, identities: identities, io: io)
        io.disconnect()
        try await handoff.value
        await daemon.endStream(session, io: io)
        try #require(await daemon.observeResult(id).code == 2)

        try await daemon.finishForeground(initial, failure: failed ? "stream failed" : nil)
        let final = await daemon.observeResult(id)
        try #require(final.code == (failed ? 1 : 0))
        try #require(final.identities == identities)
        try #require(try !LocalStorage(home: home).unfinishedRequests().contains(id))
        try await #require(throws: Problem.self) { try await daemon.finishForeground(initial) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func interruptedForegroundDoesNotInferDeliveryFromPublication() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/foregroundOwnerLoss"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let (reply, selection) = await daemon.foregroundLaunch(foreground(["app"]))
        let id = try #require(reply.operationID)
        try #require(selection != nil)
        try #require(await daemon.observeResult(id).code == 2)
        try await daemon.shutdown()

        let replacement = FakeRuntime()
        let reopened = Daemon(home: home, runtime: replacement, catalog: await daemon.catalog)
        try await reopened.restore(StartupCleanup.run(in: home))
        let result = try #require(try LocalStorage(home: home).result(id))
        try #require(result.outcomes == ["app": .achieved])
        try #require(result.code == 1)
        try #require(await reopened.observeResult(id).code == 1)
        try #require(await replacement.launchRequests == 0)
        try await reopened.shutdown()
        try trial.finish(.passed)
    }

    @Test func failedLogAttachmentDoesNotLeaveAForegroundVMRunning() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        // FakeRuntime creates a disk but no log files.
        let io = SessionIO { _, _ in }
        let result = await daemon.endpoint.streams.stream(foreground(["app"]), io: io)
        #expect(result != 0)
        let vm = try #require(await runtime.current)
        #expect(await vm.code == 0)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        #expect(try files.load()?.manuallyStopped == true)
        try await daemon.shutdown()
    }


    @Test func publishedSelectionNeedsNoSecondMembershipRead() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/publishedMembership"])
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        let daemon = try await setup()
        let project = await daemon.workspace("demo")
        let registration = try await project.registerChange(
            .up,
            specs: ["app": spec],
            selected: [],
            source: .compose(foreground: true)
        )
        let published = try await registration.selection.result()
        let vm = try #require(await runtime.current)

        // Keep the original inode and make the next path traversal fail.
        let saved = home.appendingPathExtension("held")
        try manager.moveItem(at: home, to: saved)
        do {
            defer {
                try? manager.removeItem(at: home)
                try? manager.moveItem(at: saved, to: home)
            }
            try Data().write(to: home)
            let states = try await project.reflect(.success(published), registration: registration)
            try #require(states.map(\.service) == ["app"])
        }

        _ = try await project.run(.stop, selected: ["app"])
        try #require(await vm.code == 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingPublicationReceiptStillHandsOffTheForegroundVM() async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/convergence/foregroundReadFailure",
            "boundary/executed/convergence/foregroundReceiptRepair",
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let file = try ContainerFiles(home: home, project: "demo", service: "app")
        try file.db.update { rows in
            try rows.execute(
                """
                CREATE TRIGGER drop_receipt AFTER INSERT ON request_receipts
                WHEN NEW.kind='published' BEGIN
                  DELETE FROM request_receipts WHERE request=NEW.request AND service=NEW.service;
                END;
                """
            )
        }
        let io = SessionIO { _, stderr in
            if !stderr { Issue.record("Unverified publication was exposed") }
        }
        let code = await daemon.endpoint.streams.stream(foreground(["app"]), io: io)
        try #require(code != 0)
        let vm = try #require(await runtime.current)
        try #require(await vm.code == 0)
        let disk = try #require(try file.load())
        try #require(disk.manuallyStopped)
        let candidate = try #require(try file.pendingOperation())
        try #require(candidate.committed && candidate.foreground == ["app": disk.id])
        let id = try #require(candidate.requestID)
        try #require(await runtime.gates.allSatisfy { !$0.isPublished })
        try file.db.read { rows in
            try #require(try rows.select("SELECT 1 FROM request_members WHERE outcome='achieved'").isEmpty)
            try #require(try rows.select("SELECT 1 FROM request_receipts").isEmpty)
        }
        try #require(await daemon.observeResult(id).code != 0)

        try file.db.update { try $0.execute("DROP TRIGGER drop_receipt") }
        let project = await daemon.workspace("demo")
        try await project.reconcile(runtime.networks.perform(.inspect), operations: file.pendingOperations())
        try #require(try file.load()?.id == disk.id)
        try #require(await runtime.launchRequests == 1)
        try #require(await daemon.observeResult(id).code != 0)
        try #require(
            try file.db.read { rows in
                try rows.select(
                    "SELECT service FROM request_members WHERE outcome='achieved' AND demand='create'"
                )
                    == [["app"]]
            }
        )
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func firstReplyFailureStopsCommittedContainerAndKeepsDisk() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let io = SessionIO { _, _ in throw POSIXError(.EPIPE) }
        try #require(await daemon.endpoint.streams.stream(foreground(["app"]), io: io) == 1)
        let vm = try #require(await runtime.current)
        #expect(await vm.code == 0)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let record = try #require(try files.load())
        #expect(record.manuallyStopped)
        #expect(record.pendingCreation == nil)
        try await daemon.shutdown()
    }
}


extension ForegroundTests {
    @Test func foregroundProjectionRequiresDeliveryAndIntactRecords() async throws {
        let trial = try Evidence.Trial(["boundary/executed/operation/foregroundEvidence"])
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await setup()
        let request = foreground(["app"])
        let (initial, _) = await daemon.foregroundLaunch(request)
        let id = try #require(initial.operationID)
        let store = LocalStorage(home: home)
        let presentation = OperationResponse(code: 0, stdout: "", stderr: "", identities: initial.identities)
        try #require(throws: Problem.self) { try store.capture(id, response: presentation) }

        let db = Database(home: home)
        let key = Key<OperationRequest>("operation-requests", id.uuidString)
        let saved = try #require(try db.read { try $0.data(key) })
        let changed = Data(
            String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "foregroundUp", with: "up").utf8
        )
        try #require(changed != saved)
        try db.update { try $0.write(key, changed) }
        try #require(throws: Problem.self) { try store.capture(id, response: nil) }
        try db.update { try $0.write(key, saved) }
        try await daemon.finishForeground(initial, failure: "stream failed")
        try #require(try store.result(id)?.code == 1)

        let result = Key<OperationResult>("operation-results", id.uuidString)
        try db.update { rows in
            let original = try #require(try rows.data(result))
            var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            json["code"] = 0
            try rows.write(result, JSONSerialization.data(withJSONObject: json))
        }
        try #require(throws: Problem.self) { try store.result(id) }
        try #require(await daemon.observeResult(id).code != 0)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
