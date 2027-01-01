import Domain
import Foundation
import Lifecycle
import TestSupport
import Testing

@testable import Orchestrator
@testable import Persistence

private typealias Scope = PurgeVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery

struct DiskPurgeTests {
    @Test func exploreEveryDeclaredEdge() throws {
        try Scope.verifyExploration(
            from: [.retired, .conflict],
            decision: { state, input in
                switch state.decide(input) {
                case .done: .allow
                case .reject: .deny
                case .perform(let operation): .write(operation)
                }
            },
            verify: verify
        )
    }

    private func verify(_ step: Scope.Graph.Step) throws -> DiskPurge {
        var state = step.state
        switch (Scope.expected(state, step.input), state.decide(step.input)) {
        case (.allow, .done), (.deny, .reject): return state
        case (.write(let expected, let next), .perform(let effect)) where effect == expected:
            var probe = EffectProbe(effect, delivery: step.outcome)
            var trash = state == .retired
            var journaled = true
            do {
                let advanced = try state.advance { operation in
                    try probe.perform(operation) {
                        switch operation {
                        case .unlink: trash = false
                        case .forget: journaled = false
                        }
                    }
                }
                guard advanced, state == next else { throw Problem("Unexpected cleanup state") }
            } catch is EffectProbe<Effect>.Interrupted {
                state = DiskPurge(journaled: journaled, live: false, trash: trash)
            }
            guard probe.reached, state == Scope.reopened(step.state, after: effect, delivery: step.outcome)
            else { throw Problem("Cleanup lost its durable owner") }
            return state
        default: throw Problem("Unexpected cleanup decision")
        }
    }


    @Test func missingJournalDoesNotAuthorizeOrConfirmRemovalOfAnExistingDisk() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await PurgeFixture(home: home)
        try fixture.files.db.update { try $0.put(fixture.entry.key, nil) }

        #expect(try fixture.journal.observe(fixture.entry) == .conflict)
        #expect(throws: Problem.self) { try fixture.journal.purge(fixture.entry, automatic: false) }
        #expect(try StorageIdentity(in: fixture.trash) == fixture.entry.storage)
        #expect(try fixture.files.load()?.id == fixture.replacement)
    }

    @Test(arguments: [0, 2])
    func journalRetriesNeverChargeAnotherPhysicalRemoval(priorAttempts: Int) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await PurgeFixture(home: home)
        let clock = ManualClock()
        for delay in [0, 3].prefix(priorAttempts) {
            clock.advance(by: .seconds(delay))
            _ = try #require(try fixture.journal.claim(fixture.entry, automatic: true, clock: clock))
        }
        clock.advance(by: .seconds(10))
        let fault = try WriteInterruption(in: home, diskCleanup: .before)
        defer { try? fault.remove() }
        for _ in 0..<4 {
            let journal = RetirementJournal(home: home)
            let error = try #require(throws: PendingDiskRemoval.self) {
                try journal.purge(fixture.entry, automatic: true, clock: clock)
            }
            try #require(fault.observed(error.description))
            try #require(try journal.observe(fixture.entry) == .unlinked)
            try #require(try journal.pending().first?.attempts.started == priorAttempts + 1)
            try #require(try journal.inventoryForCleanup().first?.canRetry == true)
        }
        try fault.remove()
        let catalog = try await RecoveryContractTests().makeCatalog(in: home)
        let daemon = Daemon(home: home, runtime: FakeRuntime(), catalog: catalog, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        #expect(try fixture.journal.pending().isEmpty)
        #expect(try fixture.files.load()?.id == fixture.replacement)
        try await daemon.shutdown()
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func durableContract(_ effect: Effect, _ delivery: Delivery) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await PurgeFixture(home: home)
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let prior: DiskPurge = effect == .unlink ? .retired : .unlinked
        let expected = Scope.reopened(prior, after: effect, delivery: delivery)

        if effect == .forget { try fixture.interruptAfterUnlink() }
        if delivery != .before {
            switch effect {
            case .unlink: try fixture.interruptAfterUnlink()
            case .forget: try fixture.journal.purge(fixture.entry, automatic: false)
            }
        }

        let remaining = try fixture.journal.pending()
        try #require(remaining.map(\.id) == (expected == .complete ? [] : [fixture.entry.id]))
        try #require(try ContainerFiles.isDirectory(fixture.trash) == (expected == .retired))
        try #require(try fixture.journal.observe(fixture.entry) == expected)
        try trial.finish(.passed)

        let reopened = RetirementJournal(home: home)
        for _ in 0..<2 { try reopened.purge(fixture.entry, automatic: false) }
        try #require(try reopened.pending().isEmpty)
        try #require(try !ContainerFiles.isDirectory(fixture.trash))
        try #require(try fixture.files.load()?.id == fixture.replacement)
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }
}


private struct PurgeFixture {
    let files: ContainerFiles
    let journal: RetirementJournal
    let entry: DiskRetirement
    let trash: URL
    let replacement: ContainerID

    init(home: URL) async throws {
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        journal = RetirementJournal(home: home)
        let runtime = FakeRuntime()
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        let first = try await files.prepare(boot, runtime: runtime)
        let file = files
        let intent = try #require(try file.db.read { try $0.get(file.index) })
        var operation = try RetirementOperation(file, intent: intent, expected: first)
        while try operation.advance() {}
        entry = try #require(operation.retired)
        trash = files.root.appendingPathComponent(".deleting-\(entry.id)")
        replacement = try await files.prepare(boot, runtime: runtime).id
    }

    func interruptAfterUnlink() throws {
        let trigger = try WriteInterruption(in: files.home, diskCleanup: .before)
        defer { try? trigger.remove() }
        let error = try #require(throws: PendingDiskRemoval.self) {
            try journal.purge(entry, automatic: false)
        }
        try #require(trigger.observed(error.description))
    }
}
