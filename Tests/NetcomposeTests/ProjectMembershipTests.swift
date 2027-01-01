import Domain
import Foundation
import LocalAPI
import NetworkAPI
import TestSupport
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = ProjectVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery


struct ProjectMembershipTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let runtime = FakeRuntime()
    private let spec = Spec(image: "app", command: ["run"])
    private let owner = Owner(project: "demo", service: "worker")

    private func storage() throws -> ContainerFiles {
        try ContainerFiles(home: home, project: owner.project, service: owner.service)
    }

    @Test func exploreEveryNameTransition() throws {
        try Scope.verifyExploration(
            from: [.vacant],
            decision: { state, input in
                switch state.decide(input) {
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: verify
        )
    }

    private func verify(_ step: Scope.Graph.Step) throws -> NameLifecycle {
        let transaction = TransactionID()
        let id = ContainerID()
        var slot: ServiceBinding =
            switch step.state {
            case .vacant: .vacant
            case .reserved: .reserved(transaction, id)
            case .assigned: .assigned(id)
            }
        let prior = slot
        func perform() throws {
            switch step.input {
            case .reserve: try slot.reserve(id, for: transaction)
            case .commit: try slot.resolve(transaction, id: id, commit: true)
            case .abort: try slot.resolve(transaction, id: id, commit: false)
            case .release: try slot.release(id)
            case .stale: try slot.resolve(TransactionID(), id: id, commit: true)
            }
        }

        switch Scope.expected(step.state, step.input) {
        case .deny:
            do { try perform() } catch is Problem {
                guard prior == slot else { throw Problem("Rejected operation mutated ownership") }
                return slot.phase
            }
            throw Problem("Unexpected name authority")
        case .write(let effect, let next):
            guard step.state.decide(step.input) == .perform(effect) else { throw Problem("Wrong operation") }
            var probe = EffectProbe(effect, delivery: step.outcome)
            do {
                try probe.perform(effect, perform)
                guard slot.phase == next else { throw Problem("Wrong name transition") }
            } catch is EffectProbe<Effect>.Interrupted {}
            guard probe.reached,
                slot.phase == Scope.reopened(step.state, after: effect, delivery: step.outcome),
                slot.id == (slot.phase == .vacant ? nil : id)
            else { throw Problem("Name owner changed at interruption") }
            return slot.phase
        case .allow: throw Problem("Unexpected no-op")
        }
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func reservationSurvivesOnlyItsOwnTransaction(
        _ effect: Effect,
        _ delivery: Delivery
    ) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        let files = try storage()
        let change = NetworkChange(project: "demo", requests: [owner: []])
        func reserve() throws {
            _ = try files.begin(change, creating: [owner.service], deleting: [:], declaration: nil)
        }
        if effect != .reserve { try reserve() }
        var prepared: Record?
        var removal: (TransactionID, StoppedTarget)?
        if effect == .assign || effect == .release {
            let reserved = try #require(try files.membership()?[owner.service].id)
            let disk = try await files.prepareDisk(
                runtime.resolve(spec),
                transaction: change.id,
                using: runtime
            )
            try #require(disk.id == reserved)
            prepared = disk.take()
        }

        func assign() throws {
            guard let prepared else { throw Problem("No disk") }
            try files.decide(change.id, activating: [prepared], leases: [:], declaration: nil)
        }
        if effect == .release {
            try assign()
            try files.simulateCompletion(change.id)
            let record = try #require(try files.load())
            let app = try Controller(files: files, runtime: runtime)
            try await app.apply(.stop)
            let down = try files.begin(
                NetworkChange(project: "demo", requests: [:]),
                deleting: [record.service: record.id],
                declaration: nil
            )
            removal = try await (down.id, app.stoppedTarget(for: down.id))
        }

        let before = try files.membership()?[owner.service] ?? .vacant
        func write() throws {
            switch effect {
            case .reserve: try reserve()
            case .assign: try assign()
            case .cancel: try files.simulateCompletion(change.id)
            case .release:
                guard let (id, proof) = removal else { throw Problem("No stop evidence") }
                try files.decide(id, stopped: [proof], activating: [], leases: [:], declaration: nil)
            }
        }
        switch delivery {
        case .before:
            let fault = try WriteInterruption(projectOperationIn: home, removing: effect == .cancel)
            let error = try #require(throws: Problem.self, performing: write)
            try #require(fault.observed(error.description))
            try fault.remove()
        case .after:
            var probe = EffectProbe(effect, delivery: .after)
            try #require(throws: EffectProbe<Effect>.Interrupted.self) { try probe.perform(effect, write) }
            try #require(probe.applied)
        case .success: try write()
        }

        let observed = try storage().membership()?[owner.service] ?? .vacant
        try #require(observed.phase == Scope.reopened(before.phase, after: effect, delivery: delivery))
        if delivery == .before { try #require(observed == before) }
        if observed.phase == .assigned { try #require(observed.id == prepared?.id) }
        try trial.finish(.passed)

        if delivery == .before { try write() }
        let final = try storage().membership()?[owner.service]
        for _ in 0..<2 {
            try #require(throws: Problem.self, performing: write)
            try #require(try storage().membership()?[owner.service] == final)
        }
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }


    @Test func staleCreatorCannotUseAReplacementReservation() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let files = try storage()
        func reserve() throws -> NetworkChange {
            try files.begin(
                NetworkChange(project: owner.project, requests: [owner: []]),
                creating: [owner.service],
                deleting: [:],
                declaration: nil
            )
        }
        let first = try reserve()
        let original = try #require(try files.membership()?[owner.service].id)
        try files.simulateCompletion(first.id)
        let next = try reserve()
        let current = try #require(try files.membership()?[owner.service].id)
        #expect(original != current)
        let boot = await runtime.resolve(spec)
        await #expect(throws: Problem.self) {
            _ = try await files.prepareDisk(boot, transaction: first.id, using: runtime)
        }
        #expect(try files.load() == nil)
        #expect(try files.membership()?[owner.service] == .reserved(next.id, current))
    }
}
