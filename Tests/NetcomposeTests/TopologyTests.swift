import Domain
import Foundation
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import Networking
import Session
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import NetcomposeDaemon
@testable import Orchestrator
@testable import Persistence

private actor RepairChannel: NetworkService {
    nonisolated let manager = FakeRuntime().networks
    private var loss: TopologyScenario.Command?

    func interrupt(_ event: TopologyScenario.Command) { loss = event }
    var injected: Bool { loss == nil }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .detach = command, let fault = loss {
            loss = nil
            if fault == .retryLostReply { try await manager.perform(command) }
            throw Problem("Interrupted detach")
        }
        return try await manager.perform(command)
    }
}

actor TrackedBuilder: BuilderGuest {
    nonisolated let generation = UUID()
    nonisolated let socket = URL(fileURLWithPath: "/unused")
    private let exit = AsyncStream<Void>.makeStream()
    private let networks: any NetworkService
    private(set) var isStopped = false
    private var binding: NetworkBinding?

    static let owner = Owner.builder
    init(_ networks: any NetworkService) { self.networks = networks }

    func startAndCheckWorker() async throws {
        let lan = NetworkConfig(name: "build", subnet: "10.76.0.0/24")
        let lease = try await networks.registerBuilder(BuilderID(generation), link: Attachment(lan))
        let link = NetworkBinding(lease)
        try await networks.perform(.attach(link))
        try await networks.perform(.activate(link))
        binding = link
    }

    func crash() {
        isStopped = true
        exit.continuation.finish()
    }

    func wait() async throws -> Int32 {
        for await _ in exit.stream {}
        return 0
    }

    func stop(saveCache: Bool) async throws {
        if let binding {
            try await networks.perform(.detach(binding))
            try await networks.perform(.release(binding.lease))
            try await networks.unregisterBuilder(BuilderID(generation))
        }
        isStopped = true
        exit.continuation.finish()
    }
}


extension RecoveryContractTests {
    @Test func staleLeaseTimerRepairsOnlyTheStoppedOwner() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let runtime = FakeRuntime()
        let daemon = try await setup(runtime, clock: clock)
        let project = await daemon.workspace(owner.project)
        let peer = Owner(project: owner.project, service: "worker")
        _ = try await project.run(.up, specs: ["app": connected, "worker": connected], selected: [])

        let guest = try #require(await runtime.guests[owner])
        await guest.loseDetach()
        let stopped = await daemon.handle(request(.project(.stop, nil, ["app"])))
        try #require(stopped.code == 2)
        try await clock.waitForAlarm(in: .seconds(1))

        let restarted = await daemon.handle(request(.project(.restart, nil, ["worker"])))
        try #require(restarted.code == 0)
        let before = try await runtime.networks.perform(.inspect)
        let active = try #require(before.bindings[peer])
        try #require(before.leases[owner] != nil)

        clock.advance(by: .seconds(1))
        let limit = ContinuousClock.now + .seconds(10)
        while try await runtime.networks.perform(.inspect).leases[owner] != nil {
            try #require(ContinuousClock.now < limit)
            await Task.yield()
        }
        let after = try await runtime.networks.perform(.inspect)
        #expect(after.bindings[owner] == nil)
        #expect(after.isActive(active))
        #expect(after.leases[peer] == active.lease)
        try await daemon.shutdown()
    }


    @Test(arguments: TopologyScenario.Layout.allCases)
    func topologyTransitions(_ layout: TopologyScenario.Layout) async throws {
        for input in TopologyScenario.required where input.layout == layout {
            do { try await RecordedScenario.topology(input).verify() } catch {
                Issue.record(error, "\(input.id)")
            }
        }
    }

    func runTopology(_ input: TopologyScenario, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let channel = RepairChannel()
        let runtime = FakeRuntime(networkService: channel)
        let initial = try await setup(runtime)
        let builder = BuilderVM(networks: channel) { TrackedBuilder(channel.manager) }
        let clock = ManualClock(deliverAlarms: false)
        let daemon = Daemon(
            home: home,
            runtime: runtime,
            catalog: await initial.catalog,
            builder: builder,
            clock: clock
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        let other = NetworkConfig(name: "other", subnet: "10.73.0.0/24")
        var members: [TopologyScenario.Endpoint: Owner] = [.app: owner]
        let workspace = await daemon.workspace(owner.project)
        switch input.layout {
        case .services:
            members[.peer] = Owner(project: "demo", service: "worker")
            _ = try await workspace.run(.up, specs: ["app": connected, "worker": connected], selected: [])
        case .separateProjects:
            members[.peer] = Owner(project: "other", service: "app")
            let peer = Spec(image: image, command: ["run"], networks: [Attachment(other)])
            _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
            _ = try await daemon.workspace("other").run(.up, specs: ["app": peer], selected: [])
        case .twoInterfaces:
            let dual = Spec(image: image, command: ["run"], networks: [Attachment(lan), Attachment(other)])
            _ = try await workspace.run(.up, specs: ["app": dual], selected: [])
        case .builder:
            _ = try await workspace.run(.up, specs: ["app": connected], selected: [])
            try await builder.withConnection { _ in }
        }

        let initialState = try await channel.manager.perform(.inspect)
        var previous = initialState
        var model = TopologyScenario.State()
        var expectedLaunches = members.count

        for (offset, event) in input.steps.enumerated() {
            trace.mark("\(offset)-\(event.label)")
            let target = try #require(members[event.target])
            let next = model.applying(event)
            let response: Output
            if event.command.recovery {
                clock.advance(by: .seconds(1))
                if event.command != .recover {
                    await channel.interrupt(event.command)
                    let interrupted = await daemon.reconcile(.networkChanged)
                    trace.check("injected", expected: true, actual: await channel.injected)
                    trace.check("recovery pending", expected: true, actual: interrupted.code != 0)
                    let partial = try await channel.manager.perform(.inspect)
                    for (owner, binding) in previous.bindings {
                        if let endpoint = members.first(where: { $0.value == owner })?.key,
                            model[endpoint] == .stale
                        {
                            continue
                        }
                        trace.check(
                            "live binding retained",
                            expected: true,
                            actual: partial.isActive(binding)
                        )
                    }
                }
                clock.advance(by: .seconds(3))
                response = await daemon.reconcile(.networkChanged)
            } else {
                let action: Action
                switch event.command {
                case .loseDetach:
                    let guest = try #require(await runtime.guests[target])
                    await guest.loseDetach()
                    action = .stop
                case .start: action = .start
                case .restart: action = .restart
                case .stop: action = .stop
                case .recover, .retryDetach, .retryLostReply: throw Problem("Invalid service operation")
                }
                let command = Request(
                    project: target.project,
                    service: "",
                    command: .project(action, nil, [target.service])
                )
                response = await daemon.handle(command)
            }
            let expectedStatus = event.command == .loseDetach ? 2 : (next != nil ? 0 : 1)
            trace.check("status", expected: expectedStatus, actual: Int(response.code))
            let replaces =
                next != nil
                && (event.command == .restart
                    || (event.command == .start && model[event.target] != .active))
            if replaces { expectedLaunches += 1 }
            let priorModel = model
            model = next ?? model

            let state = try await channel.manager.perform(.inspect)
            trace.check("launches", expected: expectedLaunches, actual: await runtime.launchRequests)
            let leasesMatch = members.allSatisfy { endpoint, member in
                let previousID = previous.leases[member]?.id
                let currentID = state.leases[member]?.id
                if model[endpoint] == .stopped { return currentID == nil }
                guard let currentID else { return false }
                if priorModel[endpoint] == .stopped { return true }
                if priorModel[endpoint] == .stale && target == member && replaces {
                    guard let binding = state.bindings[member] else { return false }
                    return state.isActive(binding)
                }
                return currentID == previousID
            }
            trace.check("lease identities", expected: true, actual: leasesMatch)
            trace.check("transactions", expected: 0, actual: state.transactions.count)
            trace.check("pending", expected: 0, actual: try ContainerFiles.unfinishedProjects(in: home).count)

            for endpoint in members.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                let member = try #require(members[endpoint])
                let phase = model[endpoint]
                let guest = try #require(await runtime.guests[member])
                let binding = state.bindings[member]
                let name = endpoint.rawValue
                let file = try ContainerFiles(home: home, project: member.project, service: member.service)
                let record = try #require(try file.load())
                trace.check("\(name).active", expected: phase == .active, actual: await guest.code == nil)
                trace.check(
                    "\(name).manuallyStopped",
                    expected: phase != .active,
                    actual: record.manuallyStopped
                )
                trace.check(
                    "\(name).links",
                    expected: phase == .stopped ? 0 : (input.layout == .twoInterfaces ? 2 : 1),
                    actual: state.leases[member]?.links.count ?? 0
                )
                trace.check("\(name).attached", expected: phase != .stopped, actual: binding != nil)
                if let binding {
                    trace.check("\(name).published", expected: true, actual: state.isActive(binding))
                    trace.check(
                        "\(name).newBinding",
                        expected: target == member && replaces,
                        actual: previous.bindings[member] != binding
                    )
                }
            }

            if input.layout == .builder {
                let original = try #require(initialState.bindings[TrackedBuilder.owner])
                trace.check("builder.binding", expected: true, actual: state.isActive(original))
                trace.check("builder.owned", expected: true, actual: await builder.ownsNetwork)
            }
            previous = state
        }

        clock.advance(by: .seconds(1))
        try await daemon.shutdown()
        try await builder.shutdown()
        let final = try await channel.manager.perform(.inspect)
        trace.mark("shutdown")
        trace.check("remaining leases", expected: 0, actual: final.leases.count)
        trace.check("remaining bindings", expected: 0, actual: final.bindings.count)
    }
}
