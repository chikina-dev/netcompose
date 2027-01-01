import Domain
import Foundation
import LocalAPI
import TestModel
import Testing

import struct ContainerizationOCI.Descriptor
import struct ContainerizationOCI.MediaTypes

@testable import Images
@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

struct ImageRemovalTests {
    private let tag = "docker.io/library/demo-app:latest"
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var images: URL { home.appendingPathComponent("images") }

    private struct UnusedBuilder: Builder {
        func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
            Issue.record("Unexpected build")
        }
    }

    private func install(_ version: Character, owner: String? = nil) async throws -> String {
        let descriptor = Descriptor(
            mediaType: MediaTypes.index,
            digest: "sha256:" + String(repeating: version, count: 64),
            size: 100,
            annotations: owner.map { [GeneratedTags.ownerKey: $0] }
        )
        let catalog = try ImageCatalog(path: images, builder: UnusedBuilder())
        try await catalog.store.create(description: .init(reference: tag, descriptor: descriptor))
        return descriptor.digest
    }

    private func save(_ project: String, digest: String, generated: Bool = false) async throws {
        let spec = Spec(image: tag, command: ["run"], generatedTag: generated)
        let boot = BootConfig(spec: spec, digest: digest, arguments: ["run"])
        let files = try ContainerFiles(home: home, project: project, service: "app")
        let pending = try await files.prepare(boot, runtime: FakeRuntime())
        _ = try files.activatedFixture(pending)
    }

    private func reopen() async throws -> Daemon {
        let catalog = try ImageCatalog(path: images, builder: UnusedBuilder())
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog)
        try await daemon.restore(StartupCleanup.run(in: home))
        return daemon
    }

    private func down(_ services: [String] = [], mode: RemoveImages = .all) -> Request {
        Request(project: "demo", service: "", command: .down(services, mode))
    }

    @Test(arguments: [RecoveryScenario.Timing.before, .after])
    func imageRemovalProceedsAfterDurableRetirement(_ timing: RecoveryScenario.Timing) async throws {
        let trial = try Evidence.Trial([
            "boundary/executed/retiredImage/\(timing) -> remove tag while cleanup remains"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        let daemon = try await reopen()
        let fault = try WriteInterruption(in: home, diskCleanup: timing)
        let result = await daemon.handle(down())
        try fault.remove()
        try #require(fault.observed(result.stderr))
        try #require(result.code == 0)
        try #require(try ContainerFiles.existing(in: home).isEmpty)
        let retired = try #require(try RetirementJournal(home: home).pending().first)
        let status = await daemon.handle(Request(project: "", service: "", command: .health))
        try #require(status.stdout.contains(retired.id.description))
        let images = await daemon.handle(Request(project: "demo", service: "", command: .imageList))
        try #require(!images.stdout.contains(tag))
        try await daemon.shutdown()
        let next = try await reopen()
        try #require(try RetirementJournal(home: home).pending().isEmpty)
        try await next.shutdown()
        try trial.finish(.passed)
    }

    private func interruptRemoval(generated: Bool = false) async throws -> String {
        let digest = try await install("1", owner: generated ? "demo/app" : nil)
        try await save("demo", digest: digest, generated: generated)
        let daemon = try await reopen()
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: images.path)
        let response = await daemon.handle(down(["app"]))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: images.path)
        try await daemon.shutdown()

        try #require(response.code != 0)
        try #require(response.stderr.contains("Image cleanup failed"))
        try #require(try ContainerFiles.existing(in: home).isEmpty)
        return digest
    }


    func runImageWrites(_ input: StorageScenario, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let original = try #require(try files.load())
        let list = Request(project: "demo", service: "", command: .imageList)
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        for (index, cut) in input.faults.enumerated() {
            trace.mark("interrupt-\(index + 1)")
            let daemon = try await reopen()
            let trigger = try WriteInterruption(in: home, cut: cut)
            let result = await daemon.handle(down(["app"]))
            try trigger.remove()
            trace.check("injected", expected: true, actual: trigger.observed(result.stderr))
            trace.check("failed", expected: true, actual: result.code != 0)

            let staged = cut.point == .finishImage
            let pending = try journal.database.read { try $0.get(journal.key) }
            trace.check("journal", expected: staged, actual: pending != nil)
            let saved = try files.load()
            trace.check("disk", expected: !staged, actual: saved != nil)
            if !staged { trace.check("owner", expected: true, actual: saved?.id == original.id) }
            trace.check("tag", expected: !staged, actual: await daemon.handle(list).stdout.contains(tag))
            try await daemon.shutdown()
        }

        for pass in 1...2 {
            trace.mark("recover-\(pass)")
            let daemon = try await reopen()
            let result = await daemon.handle(down(["app"]))
            trace.check("exit code", expected: 0, actual: Int(result.code))
            let pending = try journal.database.read { try $0.data(journal.key) != nil }
            trace.check("journal", expected: false, actual: pending)
            trace.check("disk", expected: false, actual: try files.load() != nil)
            trace.check("tag", expected: false, actual: await daemon.handle(list).stdout.contains(tag))
            if pass == 2 { trace.check("repeat", expected: true, actual: result.stdout.isEmpty) }
            try await daemon.shutdown()
        }
    }

    @Test func journalWriteFailureLeavesTheContainerIntact() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        let daemon = try await reopen()

        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
        let result = await daemon.handle(down())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        #expect(result.code != 0)
        let saved = try #require(try files.load())
        #expect(saved.pendingCreation != true)
        #expect(saved.boot.digest == digest)
        #expect(await daemon.handle(down()).stdout.contains("Removed " + tag))
        try await daemon.shutdown()
    }


    @Test func journalPreservesOtherServicesAndRejectsForeignEntries() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let journal = try ImageRemovalJournal(home: home, project: "demo")

        let spec = Spec(image: tag, command: ["run"], environment: ["SECRET": "never-persist"])
        let boot = BootConfig(spec: spec, digest: "digest", arguments: ["run"])
        let app = ImageUse(project: "demo", service: "app", boot: boot)
        let peer = ImageUse(project: "demo", service: "peer", boot: boot)
        _ = try journal.stage(current: [app, peer], selected: [], mode: .all)
        #expect(
            !String(decoding: try #require(journal.database.read { try $0.data(journal.key) }), as: UTF8.self)
                .contains("never-persist")
        )

        let first = try journal.stage(current: [], selected: ["app"], mode: .all)
        #expect(first.targets == [app])
        try journal.finish(first)
        let second = try journal.stage(current: [], selected: [], mode: .all)
        #expect(second.targets == [peer])
        try journal.finish(second)
        #expect(try journal.database.read { try $0.data(journal.key) } == nil)

        let foreign = ImageUse(project: "foreign", service: "app", boot: boot)
        try journal.database.update { try $0.put(journal.key, [foreign]) }
        #expect(throws: Problem.self) { try journal.stage(current: [], selected: [], mode: .all) }
    }


    @Test func delayedFinishCannotDiscardAnotherRemoval() throws {
        let trial = try Evidence.Trial(["boundary/constructed/image removal -> preserve newer work"])
        defer { try? FileManager.default.removeItem(at: home) }
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        let spec = Spec(image: tag, command: ["run"])
        let boot = BootConfig(spec: spec, digest: "digest", arguments: ["run"])
        let app = ImageUse(project: "demo", service: "app", boot: boot)
        let peer = ImageUse(project: "demo", service: "peer", boot: boot)

        let first = try journal.stage(current: [app], selected: [], mode: .all)
        let second = try journal.stage(current: [peer], selected: ["peer"], mode: .all)
        do {
            try journal.finish(first)
            Issue.record("The newer removal was discarded")
        } catch is Problem {}
        try #require(try Set(journal.database.read { try $0.get(journal.key) } ?? []) == [app, peer])
        try journal.finish(second)
        try #require(try journal.database.read { try $0.get(journal.key) } == [app])
        try trial.finish(.passed)
    }


    @Test func retryIsScopedAndSurvivesRestart() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try await interruptRemoval()
        let daemon = try await reopen()
        let list = Request(project: "demo", service: "", command: .imageList)
        #expect(await daemon.handle(list).stdout.contains(tag))
        #expect(await daemon.handle(down(["other"])).stdout.isEmpty)
        #expect(await daemon.handle(down(mode: .local)).stdout.isEmpty)
        #expect(await daemon.handle(list).stdout.contains(tag))

        let result = await daemon.handle(down(["app"]))
        #expect(result.code == 0)
        #expect(result.stdout.contains("Removed " + tag))
        #expect(await !daemon.handle(list).stdout.contains(tag))
        _ = try await install("1")
        #expect(await daemon.handle(down()).stdout.isEmpty)
        #expect(await daemon.handle(list).stdout.contains(tag))
        try await daemon.shutdown()
    }


    @Test(arguments: [false, true])
    func retryProtectsReplacement(ownerChanged: Bool) async throws {
        try await RecordedScenario.incident(ownerChanged ? .changedOwner : .replacementImage).verify()
    }

    func runReplacement(ownerChanged: Bool, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try await interruptRemoval(generated: true)
        let digest = try await install(
            ownerChanged ? "1" : "2",
            owner: ownerChanged ? "another/app" : "demo/app"
        )
        let daemon = try await reopen()
        let result = await daemon.handle(down(mode: .local))
        trace.mark("retry")
        trace.check("exit code", expected: 0, actual: Int(result.code))
        let reason = ownerChanged ? "ownership changed" : "digest changed"
        trace.check("reason", expected: true, actual: result.stdout.contains("Kept \(tag) (\(reason))"))
        let list = Request(project: "demo", service: "", command: .imageList)
        trace.check("replacement", expected: true, actual: await daemon.handle(list).stdout.contains(digest))
        try await daemon.shutdown()
    }


    @Test func malformedImageJournalDoesNotBlockPlainDown() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        let invalid = Data("invalid".utf8)
        try journal.database.update { try $0.write(journal.key, invalid) }
        let daemon = try await reopen()

        #expect(await daemon.handle(down()).code != 0)
        #expect(try ContainerFiles.existing(in: home).count == 1)
        let plain = Request(project: "demo", service: "", command: .project(.down, nil, []))
        #expect(await daemon.handle(plain).code == 0)
        #expect(try ContainerFiles.existing(in: home).isEmpty)
        #expect(try journal.database.read { try $0.data(journal.key) } == invalid)
        let list = Request(project: "demo", service: "", command: .imageList)
        #expect(await daemon.handle(list).stdout.contains(digest))
        try await daemon.shutdown()
    }


    @Test func aReplacementServiceRetiresItsPredecessorsRemovalRequest() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await interruptRemoval()
        let daemon = try await reopen()
        let replacement = Spec(image: "docker.io/library/new:1", command: ["run"])
        let up = Request(project: "demo", service: "app", command: .lifecycle(.up, replacement))
        let remove = Request(project: "demo", service: "", command: .project(.down, nil, ["app"]))
        #expect(await daemon.handle(up).code == 0)
        #expect(await daemon.handle(remove).code == 0)
        try await daemon.shutdown()

        let restarted = try await reopen()
        #expect(await restarted.handle(down()).stdout.isEmpty)
        let list = Request(project: "demo", service: "", command: .imageList)
        #expect(await restarted.handle(list).stdout.contains(digest))
        try await restarted.shutdown()
    }


    @Test func reopeningNeverClaimsAnExplicitTagWithTheSameDigest() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1", owner: "demo/app")
        try await save("demo", digest: digest, generated: true)

        let catalog = try ImageCatalog(path: images, builder: UnusedBuilder())
        let original = try await catalog.store.get(reference: tag)
        let explicit = GeneratedTags().recordingOwner(of: tag, on: original.descriptor)
        try await catalog.store.create(description: .init(reference: tag, descriptor: explicit))

        let daemon = try await reopen()
        let result = await daemon.handle(down(mode: .local))
        #expect(result.code == 0)
        #expect(result.stdout.contains("Kept " + tag))
        #expect(try await catalog.store.getOrNil(reference: tag)?.digest == digest)
        try await daemon.shutdown()
    }


    @Test func removalRechecksPhysicalOwnersAtDelivery() async throws {
        let trial = try Evidence.Trial(["boundary/executed/catalog/physicalDelivery"])
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        let daemon = try await reopen()
        let stage = home.appendingPathComponent("containers/.creating-\(ContainerID())")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let list = Request(project: "demo", service: "", command: .imageList)

        // The scan has not observed the new directory yet.
        try #require(await daemon.handle(down()).code == 1)
        try #require(await daemon.handle(list).stdout.contains(digest))
        _ = await daemon.discoverWork(.durable)
        try #require(await daemon.isolated.keys.contains { $0.hasPrefix("@disk/") })

        // The old scan still reports the directory after it was moved aside.
        try FileManager.default.moveItem(at: stage, to: home.appendingPathComponent("preserved"))
        let retry = await daemon.handle(down())
        try #require(retry.code == 0 && retry.stdout.contains("Removed " + tag))
        try #require(await !daemon.handle(list).stdout.contains(digest))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func missingPeerRecordCannotAuthorizeRemoval() async throws {
        let trial = try Evidence.Trial(["boundary/executed/catalog/missingPeer"])
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await install("1")
        try await save("demo", digest: digest)
        try await save("peer", digest: digest)
        let daemon = try await reopen()
        let peer = try ContainerFiles(home: home, project: "peer", service: "app")
        let saved = try #require(try peer.db.read { try $0.data(peer.index) })
        let list = Request(project: "demo", service: "", command: .imageList)

        try peer.db.update { try $0.write(peer.index, nil) }
        let rejected = await daemon.handle(down())
        try #require(rejected.code == 1)
        try #require(await daemon.handle(list).stdout.contains(digest))
        let journal = try ImageRemovalJournal(home: home, project: "demo")
        try #require(try journal.read().count == 1)

        try peer.db.update { try $0.write(peer.index, saved) }
        let retry = await daemon.handle(down())
        try #require(retry.code == 0 && retry.stdout.contains("Kept " + tag + " (in use)"))
        try #require(try journal.read().isEmpty)
        try #require(await daemon.handle(list).stdout.contains(digest))
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func retryRechecksReferencesAcrossProjects() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = try await interruptRemoval()
        try await save("peer", digest: digest)
        let daemon = try await reopen()
        let result = await daemon.handle(down())
        #expect(result.stdout.contains("Kept " + tag + " (in use)"))
        let list = Request(project: "demo", service: "", command: .imageList)
        #expect(await daemon.handle(list).stdout.contains(digest))
        try await daemon.shutdown()
    }
}

// Low-level fixtures use the same compare-and-replace as the admission transaction.
extension ImageRemovalJournal {
    func stage(current: [ImageUse], selected: [String], mode: RemoveImages) throws -> ImageRemoval {
        let previous = try read()
        let plan = ImageRemoval(pending: previous, current: current, selected: selected, mode: mode)
        if plan.staged != previous {
            try database.update { try replace(plan.staged, expecting: previous, in: $0) }
        }
        return plan
    }

    func finish(_ plan: ImageRemoval) throws {
        try database.update { try replace(plan.remaining, expecting: plan.staged, in: $0) }
    }
}
