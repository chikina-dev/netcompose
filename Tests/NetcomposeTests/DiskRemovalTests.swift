import Domain
import Foundation
import Lifecycle
import TestModel
import TestSupport
import Testing

@testable import Orchestrator
@testable import Persistence

private typealias Scope = RemovalVerificationScope
private typealias Effect = DiskRemoval.Effect
private typealias Probe = EffectProbe<Effect>
private typealias Delivery = Probe.Delivery


/// Durable facts survive interruption independently of the in-memory operation.
private struct DiskFacts {
    var deleting: Bool
    var moved: Bool
    var transferred: Bool

    init(deleting: Bool, moved: Bool, transferred: Bool) {
        self.deleting = deleting
        self.moved = moved
        self.transferred = transferred
    }

    init(_ state: DiskRemoval) {
        deleting = state == .deleting || state == .moved
        moved = state == .moved || state == .released
        transferred = state == .released
    }

    mutating func apply(_ effect: Effect) {
        switch effect {
        case .recordDeletion: deleting = true
        case .moveDisk: moved = true
        case .transferOwnership:
            deleting = false
            transferred = true
        }
    }

    var reopened: DiskRemoval {
        if transferred { return .released }
        return DiskRemoval(deleting: deleting, live: !moved, moved: moved)
    }

    func verify(_ prior: DiskRemoval, effect: Effect, delivery: Delivery) throws {
        let expected = Scope.reopened(prior, after: effect, delivery: delivery)
        let target = DiskFacts(expected)
        guard deleting == target.deleting, moved == target.moved, transferred == target.transferred,
            reopened == expected
        else { throw Problem("Expected \(expected), observed \(self)") }
    }
}


struct DiskRemovalTests {
    @Test func exploreEveryDeclaredEdge() throws {
        let normal = DiskRemoval(deleting: false, live: true, moved: false)
        let conflict = DiskRemoval(deleting: true, live: true, moved: true)
        try Scope.verifyExploration(
            from: [normal, conflict],
            decision: { state, input in
                switch state.decide(input) {
                case .done: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: verify
        )
    }

    private func verify(_ step: Scope.Graph.Step) throws -> DiskRemoval {
        var state = step.state
        switch (Scope.expected(state, step.input), state.decide(step.input)) {
        case (.allow, .done):
            let advanced = try state.advance(step.input) { _ in throw UnexpectedEffect() }
            guard !advanced && state == step.state else { throw Problem("Unexpected transition") }
            return state
        case (.deny, .reject):
            do {
                try state.advance(step.input) { _ in throw UnexpectedEffect() }
            } catch is Problem { return state }
            throw Problem("Conflicting storage was accepted")
        case (.write(let expected, let next), .perform(let effect)) where expected == effect:
            var facts = DiskFacts(state)
            var probe = Probe(effect, delivery: step.outcome)
            do {
                let changed = try state.advance(step.input) { action in
                    try probe.perform(action) { facts.apply(action) }
                }
                guard changed, step.outcome == .success, state == next else {
                    throw Problem("Incorrect removal transition")
                }
            } catch is Probe.Interrupted {
                guard state == step.state else { throw Problem("Advanced without confirmation") }
                state = facts.reopened
            }
            guard probe.reached, probe.applied == (step.outcome != .before) else { throw UnexpectedEffect() }
            try facts.verify(step.state, effect: effect, delivery: step.outcome)
            return state
        default: throw Problem("Unexpected removal decision")
        }
    }

    private struct UnexpectedEffect: Error {}


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func durableContract(_ effect: Effect, _ delivery: Delivery) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await RemovalFixture(home: home)
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])

        let prior = try fixture.interrupt(effect, delivery: delivery)
        let facts = try fixture.read()
        try facts.verify(prior, effect: effect, delivery: delivery)
        try trial.finish(.passed)

        let reopened = try ContainerFiles(home: home, project: "demo", service: "app")
        _ = try reopened.transferInterruptedRemoval(matching: fixture.record.id)
        try #require(try reopened.transferInterruptedRemoval(matching: fixture.record.id) == nil)
        let journal = RetirementJournal(home: home)
        for retired in try journal.pending() { try journal.purge(retired, automatic: false) }

        let preserved = effect == .recordDeletion && delivery == .before
        try #require(try reopened.inspect().kind == (preserved ? .blocked : .absent))
        try #require(try journal.pending().isEmpty)
        try #require(try ContainerFiles.isDirectory(fixture.live) == preserved)
        try #require(try !ContainerFiles.isDirectory(fixture.moved))
        if delivery != .success {
            try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func locationRequiresExactlyOneMatchingPath(live: Bool, moved: Bool) {
        let stored = DiskRemoval(deleting: false, live: live, moved: moved)
        let pending = DiskRemoval(deleting: true, live: live, moved: moved)
        #expect(stored == (live && !moved ? .indexed : .conflict))
        if live == moved {
            #expect(pending == .conflict)
        } else {
            #expect(pending == (live ? .deleting : .moved))
        }
    }

    @Test func conflictingLocationsNeverAuthorizeDeletion() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await RemovalFixture(home: home)
        _ = try fixture.interrupt(.recordDeletion, delivery: .after)
        try FileManager.default.createDirectory(at: fixture.moved, withIntermediateDirectories: false)
        #expect(throws: Problem.self) {
            try fixture.files.transferInterruptedRemoval(matching: fixture.record.id)
        }
        #expect(try ContainerFiles.isDirectory(fixture.live))
        #expect(try ContainerFiles.isDirectory(fixture.moved))
    }

    @Test func unfinishedWithdrawalTransfersItsExistingBudgetBeforeRename() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try await RemovalFixture(home: home)
        _ = try fixture.interrupt(.recordDeletion, delivery: .after)
        let files = fixture.files
        let clock = ManualClock()
        var prior = try RecoveryAttempts().reservingNext()
        prior.retryAt = clock.wallNow.addingTimeInterval(3)
        try files.db.update { rows in
            var current = try #require(try rows.get(files.index))
            current.removalAttempts = prior
            try rows.put(files.index, current)
        }

        let queue = ResourceQueue()
        let id = fixture.record.id
        let transfer = DiskTransfer(file: files, target: id)
        try #require(throws: Problem.self) { try files.transferInterruptedRemoval(matching: ContainerID()) }
        let transferred = try await transfer.converge(on: queue, as: .transfer(id))
        let key = try #require(transferred)
        let journal = RetirementJournal(home: home, clock: clock)
        let receipt = try #require(try journal.pending().first)
        #expect(receipt.attempts == prior)
        #expect(receipt.movePending == true)
        #expect(try files.transferInterruptedRemoval(matching: id) == nil)
        let owner = DiskReclamationOwner(key: key, disks: journal, permit: .automatic)
        await #expect(throws: PendingDiskRemoval.self) {
            try await owner.converge(on: queue, as: .retirement(key))
        }
        #expect(try ContainerFiles.isDirectory(fixture.live))
        #expect(try journal.pending() == [receipt])
        clock.advance(by: .seconds(3))
        try await owner.converge(on: queue, as: .retirement(key))
        #expect(try journal.pending().isEmpty)
        #expect(try !ContainerFiles.isDirectory(fixture.live))
        #expect(try !ContainerFiles.isDirectory(fixture.moved))
    }
}


private struct RemovalFixture {
    let files: ContainerFiles
    let record: Record
    let live: URL
    let moved: URL

    init(home: URL) async throws {
        let runtime = FakeRuntime()
        files = try ContainerFiles(home: home, project: "demo", service: "app")
        let boot = await runtime.resolve(Spec(image: "app", command: ["run"]))
        record = try await files.prepare(boot, runtime: runtime)
        live = try files.directory
        moved = files.root.appendingPathComponent(".deleting-\(record.id)")
    }

    func read() throws -> DiskFacts {
        let index = try files.db.read { try $0.get(files.index) }
        let retired = try RetirementJournal(home: files.home).pending()
        let liveExists = try ContainerFiles.isDirectory(live)
        let movedExists = try ContainerFiles.isDirectory(moved)
        try #require(liveExists != movedExists)
        if let index {
            try #require(index.id == record.id && retired.isEmpty)
            return DiskFacts(deleting: index.deleting, moved: movedExists, transferred: false)
        }
        try #require(retired.map(\.id) == [record.id] && movedExists)
        return DiskFacts(deleting: false, moved: movedExists, transferred: true)
    }

    func interrupt(_ effect: Effect, delivery: Delivery) throws -> DiskRemoval {
        let intent = try #require(try files.db.read { try $0.get(files.index) })
        var operation = try RetirementOperation(files, intent: intent, expected: record)
        let required: DiskRemoval
        switch effect {
        case .recordDeletion: required = .indexed
        case .moveDisk:
            try #require(try operation.advance())
            required = .deleting
        case .transferOwnership:
            try #require(try operation.advance())
            try #require(try operation.advance())
            required = .moved
        }
        try #require(operation.phase == required)
        if delivery == .before {
            try prevent(effect) { _ = try operation.advance() }
        } else {
            let acknowledged = try operation.advance()
            if delivery == .success { try #require(acknowledged) }
        }
        return required
    }

    private func prevent(_ effect: Effect, _ operation: () throws -> Void) throws {
        switch effect {
        case .moveDisk:
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: live.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: live.path)
            }
            try #require(throws: Problem.self, performing: operation)
        case .recordDeletion, .transferOwnership:
            let write: RecoveryScenario.Effect = effect == .recordDeletion ? .deletingRecord : .forgetDisk
            let input = try #require(
                RecoveryScenario.required.first {
                    $0.primary.effect == write && $0.primary.timing == .before
                }
            )
            let fault = try #require(try DatabaseFault(in: files.home, fault: input.primary))
            defer { try? fault.remove() }
            let failure = try #require(throws: Problem.self, performing: operation)
            try #require(fault.observed(failure.description))
        }
    }
}
