import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Networking
import TestSupport
import Testing

private typealias SessionScope = SessionVerificationScope
private typealias LinkScope = AttachmentVerificationScope

struct NetworkSessionTests {
    @Test func preparationMustCompleteBeforeAdmission() throws {
        try SessionScope.verifyExploration(
            from: [.unclaimed],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: { step in
                var state = step.state
                switch (SessionScope.expected(state, step.input), state.decide(step.input)) {
                case (.allow, .allow), (.deny, .reject): return state
                case (.write(let expected, let next), .perform(let effect)) where expected == effect:
                    var probe = EffectProbe(effect, delivery: step.outcome)
                    do {
                        try probe.perform(effect) {}
                        try state.confirm(effect)
                        guard state == next else { throw Problem("Skipped network recovery step") }
                    } catch is EffectProbe<SessionScope.Effect>.Interrupted {
                        state = .unclaimed
                    }
                    guard probe.reached else { throw Problem("Missing network effect") }
                    return state
                default: throw Problem("Unexpected network permission")
                }
            }
        )
    }


    @Test(arguments: SessionScope.Effect.allCases, SessionScope.Delivery.allCases)
    fileprivate func recoveryRechecksTheSession(
        _ effect: SessionScope.Effect,
        _ delivery: SessionScope.Delivery
    ) async throws {
        let trial = try Evidence.Trial([SessionScope.contract(effect, delivery)])
        let transport = SessionTransport(effect: effect, delivery: delivery)
        let manager = transport.manager
        let lease = try await manager.registerBuilder(
            BuilderID(),
            link: Attachment(NetworkConfig(name: "builder", subnet: "10.52.1.0/24"))
        )
        let binding = NetworkBinding(lease)
        try await manager.perform(.attach(binding))
        try await manager.perform(.activate(binding))
        let before = try await manager.perform(.inspect)
        let request = SessionHandoff(instance: before.instance, previous: before.session)
        let ranges: Set<String> = ["10.52.2.0/24"]
        let session = NetworkSession(request, subnets: ["demo": ranges])

        if delivery == .success {
            _ = try await session.establish { try await transport.send($0) }
        } else {
            await #expect(throws: SessionTransport.Interruption.self) {
                _ = try await session.establish { try await transport.send($0) }
            }
        }
        try #require(await transport.reached)
        let interrupted = try await manager.perform(.inspect)
        let applied = delivery != .before
        try #require((before.session != interrupted.session) == (effect != .handoff || applied))
        let retired =
            delivery == .success || effect == .restoreReservations || (effect == .retireBuilder && applied)
        try #require((interrupted.registrations[.builder] == nil) == retired)
        let restored = delivery == .success || (effect == .restoreReservations && applied)
        try #require(await manager.reservedSubnets() == (restored ? ranges : []))
        try trial.finish(.passed)

        var epoch: NetworkEpoch?
        for _ in 0..<2 {
            let ready = try await session.establish { try await transport.send($0) }
            try epoch?.verify(ready.snapshot)
            epoch = NetworkEpoch(ready.snapshot)
            try #require(ready.snapshot.bindings.isEmpty && ready.snapshot.leases.isEmpty)
            try #require(ready.snapshot.registrations[.builder] == nil)
            try #require(await manager.reservedSubnets() == ranges)
        }
        if delivery != .success {
            try Evidence.Trial([SessionScope.recovery(effect, delivery)]).finish(.passed)
        }
    }


    @Test func observationAndHandoffAloneCannotAuthorizeNetworkChanges() async throws {
        let manager = FakeRuntime().networks
        let initial = try await manager.perform(.inspect)
        let request = SessionHandoff(instance: initial.instance, previous: initial.session)
        let mutation = NetworkCommand.declare("demo", ["10.58.0.0/24"])
        var gate = NetworkSession.Gate()

        try gate.admit(.inspect, authority: nil)
        #expect(throws: Problem.self) { try gate.admit(mutation, authority: NetworkEpoch(initial)) }
        try gate.begin()
        let handoff = try await manager.perform(.handoff(request))
        let owner = NetworkEpoch(handoff)
        #expect(throws: Problem.self) { try gate.admit(mutation, authority: owner) }
        #expect(throws: Problem.self) { try gate.begin() }
        gate.abandon()
        #expect(throws: Problem.self) { try gate.admit(mutation, authority: owner) }

        try gate.begin()
        let ready = try await manager.establish(NetworkSession(request, subnets: [:]))
        #expect(throws: Problem.self) { try gate.open(ready, authority: NetworkEpoch(initial)) }
        try gate.open(ready, authority: owner)
        #expect(throws: Problem.self) { try gate.admit(.handoff(request), authority: owner) }
        #expect(throws: Problem.self) { try gate.admit(mutation, authority: NetworkEpoch(initial)) }
        try gate.admit(mutation, authority: owner)
        try gate.admit(.retireRequests, authority: owner)
        #expect(throws: Problem.self) { try gate.admit(mutation, authority: owner) }
        try gate.admit(.inspect, authority: owner)
    }


    @Test func matchingEpochWithoutAppliedRangesCannotCompletePreparation() async throws {
        let trial = try Evidence.Trial(["boundary/executed/reassessment/missing range receipt"])
        let manager = FakeRuntime().networks
        let old = try await manager.perform(.inspect)
        let request = SessionHandoff(instance: old.instance, previous: old.session)
        let ranges: Set<String> = ["10.55.1.0/24"]
        let session = NetworkSession(request, subnets: ["demo": ranges])
        await #expect(throws: Problem.self) {
            _ = try await session.establish { command in
                if case .declare = command { return try await manager.perform(.inspect) }
                return try await manager.perform(command)
            }
        }
        try #require(await manager.reservedSubnets().isEmpty)
        let ready = try await manager.establish(session)
        try #require(ready.snapshot.protectedSubnets["demo"] == ranges)
        try trial.finish(.passed)
    }

    @Test func changedEpochCannotCompletePreparation() async throws {
        let manager = FakeRuntime().networks
        let prior = try await manager.perform(.inspect)
        let handoff = SessionHandoff(instance: prior.instance, previous: prior.session)
        let session = NetworkSession(handoff, subnets: ["demo": ["10.55.0.0/24"]])
        await #expect(throws: Problem.self) {
            _ = try await session.establish { command in
                if case .declare = command { return try await manager.perform(.retireRequests) }
                return try await manager.perform(command)
            }
        }
    }
}


private actor SessionTransport {
    struct Interruption: Error {}
    nonisolated let manager = FakeRuntime().networks
    let effect: SessionScope.Effect
    let delivery: SessionScope.Delivery
    private(set) var reached = false

    init(effect: SessionScope.Effect, delivery: SessionScope.Delivery) {
        self.effect = effect
        self.delivery = delivery
    }

    func send(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let target: Bool
        switch (effect, command) {
        case (.handoff, .handoff), (.retireBuilder, .builder), (.restoreReservations, .declare):
            target = !reached
        default: target = false
        }
        if target {
            reached = true
            if delivery == .before { throw Interruption() }
        }
        let result = try await manager.perform(command)
        if target && delivery == .after { throw Interruption() }
        return result
    }
}


struct AttachmentLifecycleTests {
    private struct Edge: Hashable {
        let state: AttachmentLifecycle
        let input: AttachmentLifecycle.Input
        let outcome: LinkScope.Delivery
    }

    @Test func everyMutationIsCheckedAgainstTheManager() async throws {
        var results = [Edge: AttachmentLifecycle]()
        for state in AttachmentLifecycle.allCases {
            for input in AttachmentLifecycle.Input.allCases {
                guard case .write(let effect, _) = LinkScope.expected(state, input) else { continue }
                for delivery in LinkScope.Delivery.allCases {
                    let edge = Edge(state: state, input: input, outcome: delivery)
                    results[edge] = try await exercise(edge, effect)
                }
            }
        }

        try LinkScope.verifyExploration(
            from: [.detached],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: { step in
                let edge = Edge(state: step.state, input: step.input, outcome: step.outcome)
                switch (LinkScope.expected(step.state, step.input), step.state.decide(step.input)) {
                case (.allow, .allow), (.deny, .reject): return step.state
                case (.write(let expected, _), .perform(let actual)) where expected == actual:
                    guard let state = results[edge] else { throw Problem("Missing attachment result") }
                    return state
                default: throw Problem("Unexpected attachment permission")
                }
            }
        )
    }

    private func exercise(_ edge: Edge, _ effect: LinkScope.Effect) async throws -> AttachmentLifecycle {
        let trial = try Evidence.Trial([LinkScope.contract(effect, edge.outcome)])
        let manager = FakeRuntime().networks
        let owner = Owner(project: "demo", service: "app")
        let request = Attachment(NetworkConfig(name: "lan", subnet: "10.42.0.0/24"))
        let lease = try #require(try await manager.reserve([owner: [request]])[owner])
        let binding = NetworkBinding(lease)
        if edge.state != .detached { try await manager.perform(.attach(binding)) }
        if edge.state == .active { try await manager.perform(.activate(binding)) }

        let command: NetworkCommand =
            switch effect {
            case .bind: .attach(binding)
            case .publish: .activate(binding)
            case .unbind: .detach(binding)
            }
        if edge.outcome != .before { try await manager.perform(command) }
        let snapshot = try await manager.perform(.inspect)
        let phase: AttachmentLifecycle =
            snapshot.bindings[owner] == nil
            ? .detached : (snapshot.isActive(binding) ? .active : .attached)
        try #require(phase == LinkScope.reopened(edge.state, after: effect, delivery: edge.outcome))
        try #require(snapshot.leases[owner] == lease)
        let stale = NetworkBinding(lease)
        await #expect(throws: Problem.self) { try await manager.perform(.activate(stale)) }
        await #expect(throws: Problem.self) { try await manager.perform(.detach(stale)) }
        if phase != .detached {
            await #expect(throws: Problem.self) { try await manager.perform(.release(lease)) }
        }
        try trial.finish(.passed)

        for _ in 0..<2 {
            let current = try await manager.perform(.inspect)
            if current.bindings[owner] == binding { try await manager.perform(.detach(binding)) }
            try await manager.perform(.release(lease))
            let final = try await manager.perform(.inspect)
            try #require(final.leases.isEmpty && final.bindings.isEmpty && final.names.isEmpty)
        }
        if edge.outcome != .success {
            try Evidence.Trial([LinkScope.recovery(effect, edge.outcome)]).finish(.passed)
        }
        return phase
    }
}


extension NetworkSessionTests {
    @Test func startupAbsenceIsBoundToOnePeerAndOwner() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/startupAbsence"])
        let peer = FakeRuntime().networks
        let other = FakeRuntime().networks
        let prior = try await peer.perform(.inspect)
        let request = SessionHandoff(instance: prior.instance, previous: prior.session)
        let session = NetworkSession(request, subnets: [:])
        let ready = try await peer.establish(session)
        let duplicate = ready
        let app = Owner(project: "demo", service: "app")
        let db = Owner(project: "demo", service: "db")

        try #require(!ready.takeAbsence(for: app, matching: prior, from: peer))
        try #require(!ready.takeAbsence(for: app, matching: ready.snapshot, from: other))
        try #require(ready.takeAbsence(for: app, matching: ready.snapshot, from: peer))
        try #require(!duplicate.takeAbsence(for: app, matching: ready.snapshot, from: peer))
        try #require(duplicate.takeAbsence(for: db, matching: ready.snapshot, from: peer))
        try trial.finish(.passed)
    }
}
