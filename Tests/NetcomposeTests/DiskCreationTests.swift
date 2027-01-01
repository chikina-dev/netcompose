import Domain
import Foundation
import Orchestrator
import TestSupport
import Testing

@testable import Persistence

private typealias Scope = CreationVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery

/// Only the index and physical locations survive a crash. The creator's
/// knowledge of the unpacked and configured stages cannot be reconstructed.
private struct CreationFacts {
    var indexed: Bool
    var staged: Bool
    var published: Bool

    init(indexed: Bool, staged: Bool, published: Bool) {
        self.indexed = indexed
        self.staged = staged
        self.published = published
    }

    init(_ state: DiskCreation) {
        indexed = state == .registered || state == .prepared
        staged = state != .empty && state != .prepared
        published = state == .prepared
    }

    var reopened: DiskCreation {
        DiskCreation(indexed: indexed, staged: staged, published: published)
    }

    mutating func apply(_ effect: Effect) {
        switch effect {
        case .createStage: staged = true
        case .unpack, .writeConfiguration: break
        case .register: indexed = true
        case .publish:
            published = true
            staged = false
        case .discardStage: staged = false
        }
    }

    func verify(_ prior: DiskCreation, _ effect: Effect, _ delivery: Delivery) throws {
        let expected = Scope.reopened(prior, after: effect, delivery: delivery)
        let target = CreationFacts(expected)
        guard target.staged == staged, target.indexed == indexed, target.published == published,
            reopened == expected
        else { throw Problem("Expected \(expected), observed \(self)") }
    }
}


struct DiskCreationTests {
    @Test func exploreEveryDeclaredEdge() throws {
        try Scope.verifyExploration(
            from: [.empty, .conflict],
            decision: { phase, input in
                switch phase.decide(input) {
                case .done: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: verify
        )
    }

    private func verify(_ step: Scope.Graph.Step) throws -> DiskCreation {
        var phase = step.state
        switch (Scope.expected(phase, step.input), phase.decide(step.input)) {
        case (.allow, .done), (.deny, .reject): return phase
        case (.write(let expected, let next), .perform(let effect)) where effect == expected:
            var facts = CreationFacts(phase)
            var probe = EffectProbe(effect, delivery: step.outcome)
            do {
                try probe.perform(effect) { facts.apply(effect) }
                try phase.confirm(effect, for: step.input)
                guard phase == next else { throw Problem("Unexpected creation state") }
            } catch is EffectProbe<Effect>.Interrupted {
                phase = facts.reopened
            }
            try facts.verify(step.state, effect, step.outcome)
            return phase
        default: throw Problem("Unexpected creation decision")
        }
    }


    @Test func projectReplacementInvalidatesTheInFlightCreation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        _ = try await cut(&creation, .register, .before, files, runtime)
        let replacement = ProjectMetadata()
        try files.db.update { try $0.put(files.projectKey, replacement) }

        await #expect(throws: Problem.self) { _ = try await creation.advance(using: runtime) }
        #expect(try creation.resolveFailure() == nil)
        #expect(try files.inspect().kind == .absent)
        #expect(try files.db.read { try $0.get(files.projectKey)?.id } == replacement.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.root.path).isEmpty)
    }

    @Test func failedPublicationCannotDiscardAReplacementDisk() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        _ = try await cut(&creation, .register, .success, files, runtime)
        let registered = try #require(try files.db.read { try $0.get(files.index) })
        let folder = files.root.appendingPathComponent(".creating-\(creation.id)")
        let disk = folder.appendingPathComponent("rootfs.ext4")
        let original = home.appendingPathComponent("original")
        try FileManager.default.moveItem(at: disk, to: original)
        try Data("replacement".utf8).write(to: disk)

        await #expect(throws: Problem.self) { _ = try await creation.advance(using: runtime) }
        #expect(throws: Problem.self) { _ = try creation.resolveFailure() }
        #expect(throws: Problem.self) { try ContainerFiles.resumeCreations(in: home, project: "demo") }
        try #require(try files.db.read { try $0.get(files.index) } == registered)
        #expect(try Data(contentsOf: disk) == Data("replacement".utf8))

        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: original, to: disk)
        try ContainerFiles.resumeCreations(in: home, project: "demo")
        #expect(try files.inspect().record?.id == registered.id)
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func durableContract(_ effect: Effect, _ delivery: Delivery) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try ContainerFiles(home: home, project: "demo", service: "app")
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        var creation = try DiskPreparation(files, boot: boot, transaction: files.reserveFixtureDisk())
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let prior = try await cut(&creation, effect, delivery, files, runtime)

        let id = creation.id
        let index = try files.db.read { try $0.get(files.index) }
        let stage = files.root.appendingPathComponent(".creating-\(id)")
        let live = files.root.appendingPathComponent(id.description)
        let facts = try CreationFacts(
            indexed: index != nil,
            staged: ContainerFiles.isDirectory(stage),
            published: ContainerFiles.isDirectory(live)
        )
        try facts.verify(prior, effect, delivery)
        if let index { try #require(index.id == id && index.pendingCreation == true) }
        if facts.staged {
            let applied = delivery != .before
            let unpacked =
                effect == .unpack ? applied : [.writeConfiguration, .register, .publish].contains(effect)
            let configured = effect == .writeConfiguration ? applied : [.register, .publish].contains(effect)
            try #require(
                FileManager.default.fileExists(atPath: stage.appendingPathComponent("rootfs.ext4").path)
                    == unpacked
            )
            try #require(
                FileManager.default.fileExists(atPath: stage.appendingPathComponent("config.json").path)
                    == configured
            )
        }
        try trial.finish(.passed)

        for _ in 0..<2 {
            try ContainerFiles.resumeCreations(in: home, project: "demo")
            try ContainerFiles.discardAbandonedCreations(in: home)
        }
        try #require(try !ContainerFiles.isDirectory(stage))
        if facts.indexed {
            let state = try files.inspect()
            try #require(state.kind == .blocked && state.record?.id == id && state.record?.boot == boot)
            try #require(try StorageIdentity(in: live) == index?.storage)
        } else {
            try #require(try files.inspect().kind == .absent)
            try #require(try !ContainerFiles.isDirectory(live))
        }
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }

    private func cut(
        _ creation: inout DiskPreparation,
        _ target: Effect,
        _ delivery: Delivery,
        _ files: ContainerFiles,
        _ runtime: FakeRuntime
    ) async throws -> DiskCreation {
        let order: [Effect] = [.createStage, .unpack, .writeConfiguration, .register, .publish]
        if target == .discardStage {
            _ = try await creation.advance(using: runtime)
            if delivery != .before { try ContainerFiles.discardAbandonedCreations(in: files.home) }
            return .abandoned
        }

        for effect in order {
            let prior = creation.phase
            try #require(prior.decide(.prepare) == .perform(effect))
            if effect == target, delivery == .before { return prior }
            let advanced = try await creation.advance(using: runtime)
            if effect == target {
                if delivery == .success { try #require(advanced) }
                return prior
            }
        }
        throw Problem("Unclassified disk creation effect")
    }
}
