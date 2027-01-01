import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

struct NetworkOrderTests {
    @Test func subnetReleaseRequiresTheRightOwnerAndNoOutstandingUsers() async throws {
        let trial = try Evidence.Trial(["boundary/executed/recovery/release authority"])
        let manager = FakeRuntime().networks
        let project = "demo"
        let worker = Owner(project: project, service: "app")
        let network = NetworkConfig(name: "lan", subnet: "10.72.0.0/24")
        let definition = NetworkDefinition(
            project: project,
            declaration: Declaration(),
            reservations: NetworkReservations([:], unattached: [network])
        )
        try await manager.perform(.define(definition))
        try await manager.perform(.declare("other", ["10.73.0.0/24"]))

        for owner in [nil, ProjectID()] {
            await #expect(throws: Problem.self) {
                try await manager.perform(.declare(project, [], retiring: owner))
            }
        }
        let clear = NetworkCommand.declare(project, [], retiring: definition.declaration.id)
        let lease = try #require(try await manager.reserve([worker: [Attachment(network)]])[worker])
        await #expect(throws: Problem.self) { try await manager.perform(clear) }
        let retirement = NetworkChange(project: project, requests: [:], retireProject: true)
        await #expect(throws: Problem.self) { try await manager.perform(.prepare(retirement)) }
        try #require(try await manager.perform(.inspect).leases[worker] == lease)
        try await manager.perform(.release(lease))

        let change = NetworkChange(project: project, requests: [:])
        try await manager.perform(.prepare(change))
        await #expect(throws: Problem.self) { try await manager.perform(clear) }
        try #require(await manager.reservedSubnets() == ["10.72.0.0/24", "10.73.0.0/24"])
        try await manager.perform(.abort(change.id))
        try await manager.perform(clear)
        try await manager.perform(clear)
        try #require(await manager.reservedSubnets() == ["10.73.0.0/24"])
        try trial.finish(.passed)
    }

    @Test func concurrentDetachRevokesTheEarlierAttachButNotOtherOwners() async throws {
        let manager = FakeRuntime().networks
        let owner = Owner(project: "demo", service: "app")
        let link = Attachment(NetworkConfig(name: "lan", subnet: "10.17.0.0/24"))
        let lease = try #require(try await manager.reserve([owner: [link]])[owner])
        let binding = NetworkBinding(lease)
        let session = try await manager.perform(.inspect).session
        try await manager.perform(.attach(binding))
        var sender = NetworkDelivery.Sender()
        let earlier = try sender.begin(for: .attach(binding))
        let independent = try sender.begin(for: .declare("other", ["10.18.0.0/24"]))
        let later = try sender.begin(for: .detach(binding))
        _ = try await manager.receive(.detach(binding), session: session, delivery: later)
        #expect(!sender.isCurrent(earlier))
        #expect(sender.isCurrent(independent))
        await #expect(throws: Problem.self) {
            try await manager.receive(.attach(binding), session: session, delivery: earlier)
        }
        _ = try await manager.receive(
            .declare("other", ["10.18.0.0/24"]),
            session: session,
            delivery: independent
        )
        await #expect(throws: Problem.self) { try await manager.interfaces(for: binding, session: session) }
        #expect(try await manager.perform(.inspect).bindings.isEmpty)
        #expect(await manager.reservedSubnets() == ["10.18.0.0/24"])
    }

    @Test func sameRevisionCannotReplaceCommittedReservations() async throws {
        let manager = FakeRuntime().networks
        let declaration = Declaration()
        let project = "demo"
        let spec = Spec(
            image: "app",
            command: ["run"],
            networks: [Attachment(NetworkConfig(name: "lan", subnet: "10.18.0.0/24"))]
        )
        let current = NetworkDefinition(
            project: project,
            declaration: declaration,
            reservations: NetworkReservations(["app": spec])
        )
        try await manager.perform(.define(current))
        let replacement = NetworkDefinition(project: project, declaration: declaration, reservations: .init())
        await #expect(throws: Problem.self) { try await manager.perform(.define(replacement)) }
        #expect(await manager.reservedSubnets() == ["10.18.0.0/24"])
    }

    @Test func replayedHandoffDoesNotReuseDeliveryNumbers() async throws {
        let manager = FakeRuntime().networks
        let prior = try await manager.perform(.inspect)
        let request = SessionHandoff(instance: prior.instance, previous: prior.session)
        let owned = try await manager.perform(.handoff(request))
        var sender = NetworkDelivery.Sender()
        let restore = NetworkCommand.declare("demo", ["10.6.0.0/24"])
        let lost = try sender.begin(for: restore)
        _ = try await manager.receive(restore, session: owned.session, delivery: lost)
        sender.invalidate()
        #expect(!sender.isCurrent(lost))
        let retry = try await manager.perform(.handoff(request))
        #expect(retry.session == owned.session)
        _ = try await manager.receive(restore, session: retry.session, delivery: sender.begin(for: restore))
        await #expect(throws: Problem.self) {
            try await manager.receive(restore, session: owned.session, delivery: lost)
        }
    }

    @Test func onlyOutstandingCallsCanArriveOutOfOrder() throws {
        var sender = NetworkDelivery.Sender()
        var receiver = NetworkDelivery.Receiver()
        let first = try sender.begin(for: .inspect)
        let expired = try sender.begin(for: .inspect)
        let active = try sender.begin(for: .inspect)
        try receiver.accept(active)
        sender.finish(expired)
        let next = try sender.begin(for: .inspect)
        let decoded = try JSONDecoder().decode(NetworkDelivery.self, from: JSONEncoder().encode(next))
        try receiver.accept(decoded)

        #expect(throws: Problem.self) { try receiver.accept(expired) }
        #expect(throws: Problem.self) { try receiver.accept(active) }
        try receiver.accept(first)
        #expect(throws: Problem.self) { try receiver.accept(first) }
    }

    @Test func clearingAnExclusionInvalidatesItsTimedOutRegistration() async throws {
        let manager = FakeRuntime().networks
        let session = try await manager.perform(.inspect).session
        let id = UUID()
        var sender = NetworkDelivery.Sender()
        let lost = try sender.begin(for: .exclude(id, ["10.1.0.0/24"]))
        sender.finish(lost)

        _ = try await manager.receive(
            .exclude(id, nil),
            session: session,
            delivery: sender.begin(for: .exclude(id, nil))
        )
        await #expect(throws: Problem.self) {
            try await manager.receive(.exclude(id, ["10.1.0.0/24"]), session: session, delivery: lost)
        }
        #expect(await manager.reservedSubnets().isEmpty)
    }

    @Test func exclusionCleanupSurvivesTwoLostReleasesAndAConcurrentCall() async throws {
        let manager = FakeRuntime().networks
        let session = try await manager.perform(.inspect).session
        var sender = NetworkDelivery.Sender()
        func send(_ command: NetworkCommand) async throws {
            let delivery = try sender.begin(for: command)
            defer { sender.finish(delivery) }
            _ = try await manager.receive(command, session: session, delivery: delivery)
        }

        let expired = UUID()
        let live = UUID()
        try await send(.exclude(expired, ["10.1.0.0/24"]))
        let old = try sender.begin(for: .declare("other", []))
        let release = NetworkCommand.exclude(expired, nil)
        let dropped = try (0..<2).map { _ in
            let delivery = try sender.begin(for: release)
            sender.finish(delivery)
            return delivery
        }

        try await send(.exclude(live, ["10.2.0.0/24"]))
        _ = try await manager.receive(.declare("other", []), session: session, delivery: old)
        for delayed in dropped {
            await #expect(throws: Problem.self) {
                try await manager.receive(release, session: session, delivery: delayed)
            }
        }
        #expect(await manager.reservedSubnets() == ["10.2.0.0/24"])
        try await send(.exclude(live, nil))
        #expect(await manager.reservedSubnets().isEmpty)
    }

    @Test func retiredDefinitionCannotReappearWithinTheSameSession() async throws {
        let manager = FakeRuntime().networks
        let session = try await manager.perform(.inspect).session
        var sender = NetworkDelivery.Sender()
        func send(_ command: NetworkCommand) async throws {
            let delivery = try sender.begin(for: command)
            defer { sender.finish(delivery) }
            _ = try await manager.receive(command, session: session, delivery: delivery)
        }

        let project = "demo"
        let old = NetworkDefinition(project: project, declaration: Declaration(), reservations: .init())
        try await send(.define(old))
        let late = try sender.begin(for: .define(old))
        sender.finish(late)

        var down = NetworkChange(project: project, requests: [:], retireProject: true)
        down.desired = old.declaration
        down.base = old.declaration.revision
        try await send(.prepare(down))
        try await send(.commit(down.id))
        await #expect(throws: Problem.self) {
            try await manager.receive(.define(old), session: session, delivery: late)
        }

        let delayedClear = try sender.begin(for: .declare(project, []))
        sender.finish(delayedClear)
        var replacement = NetworkChange(project: project, requests: [:])
        replacement.desired = Declaration()
        replacement.base = 0
        try await send(.prepare(replacement))
        try await send(.commit(replacement.id))
        await #expect(throws: Problem.self) {
            try await manager.receive(.declare(project, []), session: session, delivery: delayedClear)
        }
        let snapshot = try await manager.perform(.inspect)
        #expect(snapshot.declarations[project]?.id == replacement.desired?.id)
    }
}


extension RecoveryContractTests {
    @Test func restartReservesFixedAddressesBeforeDynamicReuse() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime)
        let project = await daemon.workspace(owner.project)
        let dynamicOwner = Owner(project: owner.project, service: "a")
        let fixedOwner = Owner(project: owner.project, service: "b")

        _ = try await project.single("a", action: .up, spec: connected)
        let prior = try await runtime.networks.perform(.inspect)
        let ip = try #require(prior.leases[dynamicOwner]?.links.first?.ip)
        _ = try await project.single("a", action: .stop, spec: nil)
        let fixed = Spec(image: image, command: ["run"], networks: [Attachment(lan, ip: ip)])
        _ = try await project.single("b", action: .up, spec: fixed)
        _ = try await project.single("b", action: .stop, spec: nil)

        let result = await daemon.handle(request(.project(.restart, nil, [])))
        try #require(result.code == 0, "\(result.stderr)")
        let state = try await runtime.networks.perform(.inspect)
        let dynamic = try #require(state.leases[dynamicOwner]?.links.first)
        #expect(dynamic.ip != ip)
        #expect(state.leases[fixedOwner]?.links.first?.ip == ip)
        try await daemon.shutdown()
    }
}


private actor SuspendedDefinition: NetworkService {
    let service = FakeRuntime().networks
    let entered = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    private(set) var applications = 0

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .define = command {
            applications += 1
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        return try await service.perform(command)
    }
}

extension NetworkOrderTests {
    @Test func concurrentOwnersShareOnlyTheSameNetworkDefinition() async throws {
        let trial = try Evidence.Trial(["boundary/executed/convergence/sharedDefinition"])
        let peer = SuspendedDefinition()
        let queue = ResourceQueue()
        let epoch = try await NetworkEpoch(peer.perform(.inspect))
        let definition = NetworkDefinition(
            project: "demo",
            declaration: Declaration(),
            reservations: NetworkReservations()
        )
        let owner = DefinitionReview(definition, epoch: epoch, networks: peer)
        let first = try await owner.submit(on: queue)
        defer { peer.resume.continuation.finish() }
        for await _ in peer.entered.stream {}
        let second = try await DefinitionReview(definition, epoch: epoch, networks: peer).submit(on: queue)
        try #require(first === second)

        var changed = definition
        changed.declaration.revision += 1
        let different = changed
        try await #require(throws: Problem.self) {
            try await DefinitionReview(different, epoch: epoch, networks: peer).submit(on: queue)
        }
        let foreign = NetworkEpoch(NetworkSnapshot(instance: InstanceID()))
        try await #require(throws: Problem.self) {
            try await DefinitionReview(definition, epoch: foreign, networks: peer).submit(on: queue)
        }
        peer.resume.continuation.finish()
        try await epoch.verify(first.value())
        try await epoch.verify(second.value())
        try #require(await peer.applications == 1)
        try trial.finish(.passed)
    }
}


private actor DelayedExclusion: NetworkService {
    private let manager = FakeRuntime().networks
    private var sender = NetworkDelivery.Sender()
    private var held: (NetworkCommand, NetworkDelivery, Generation)?
    private var dropRelease = true

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        let session = try await manager.perform(.inspect).session
        if case .handoff = command {
            return try await manager.receive(command, session: session)
        }
        let delivery = try sender.begin(for: command)
        defer { sender.finish(delivery) }
        if case .exclude(_, let ranges) = command {
            if ranges != nil {
                held = (command, delivery, session)
                throw Problem("Registration delayed")
            }
            if dropRelease {
                dropRelease = false
                throw Problem("Release did not arrive")
            }
        }
        return try await manager.receive(command, session: session, delivery: delivery)
    }

    func deliverLate() async throws {
        let (command, delivery, session) = try #require(held)
        _ = try await manager.receive(command, session: session, delivery: delivery)
    }
}

extension RecoveryContractTests {
    @Test func delayedExclusionCannotFollowTheLastRelease() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let trial = try Evidence.Trial(["boundary/executed/network/lateExclusion"])
        let channel = DelayedExclusion()
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(FakeRuntime(networkService: channel), clock: clock)
        let project = ProjectSpec(name: "demo", services: ["app": connected])
        let result = await daemon.handle(
            request(.prepareImages(project, .build(noCache: false), selected: []))
        )
        try #require(result.code == 1)
        let id = try #require(await daemon.exclusions.keys.first)
        clock.advance(by: .seconds(2))
        _ = await daemon.review(.exclusion(id))
        try #require(await daemon.exclusions.isEmpty)
        try await #require(throws: Problem.self) { try await channel.deliverLate() }
        try #require(try await channel.readOnlySnapshot().exclusions.isEmpty)
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
