import Domain
import Foundation
import NetworkAPI
import Networking
import Session
import TestModel
import Testing

@testable import AppleRuntime
@testable import Lifecycle
@testable import Orchestrator

private actor StartupGuest: Guest {
    typealias Action = GuestScenario.Action
    let input: GuestScenario
    private(set) var calls = [Action]()
    private(set) var failures = 0
    private(set) var running = false
    private(set) var published = false
    private(set) var started = false

    init(_ input: GuestScenario) { self.input = input }

    func apply(_ action: Action) throws {
        calls.append(action)
        let cut: GuestScenario.Cut? =
            switch failures {
            case 0: input.startup
            case 1: input.cleanup
            default: nil
            }
        let timing = cut?.action == action ? cut?.timing : nil
        if timing == .before { try inject() }
        switch action {
        case .create: running = true
        case .publish:
            guard running else { throw Problem("VM not created") }
            published = true
        case .startProcess:
            guard published else { throw Problem("Names not published") }
            started = true
        case .stop: running = false
        case .detach:
            guard !running else { throw Problem("Detached before VM stopped") }
            published = false
        }
        if timing == .after { try inject() }
    }

    private func inject() throws -> Never {
        failures += 1
        throw Problem("Lost guest operation")
    }

    func stop() throws {
        running = false
        published = false
    }

    func wait() async throws -> Int32 { throw Problem("Cannot wait for incomplete startup") }
    func execute(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) throws -> Int32 {
        throw Problem("Unexpected exec")
    }
}


extension RecoveryContractTests {
    @Test(arguments: GuestScenario.required)
    func interruptedGuestStartup(_ input: GuestScenario) async throws {
        try await RecordedScenario.guest(input).verify()
    }

    func runGuest(_ scenario: GuestScenario, trace: inout RecordedTrace) async throws {
        let guest = StartupGuest(scenario)
        let startup = GuestStartup(
            create: { try await guest.apply(.create) },
            installNames: { try await guest.apply(.publish) },
            startProcess: { try await guest.apply(.startProcess) },
            stop: { try await guest.apply(.stop) },
            detach: { try await guest.apply(.detach) }
        )

        trace.mark("startup")
        var retained: (any Guest)?
        var pendingDetach = false
        let outcome = await GuestStartup.launch {
            (startup, guest)
        } onPreparationFailure: {
            try? await guest.apply(.detach)
        }
        switch outcome {
        case .running:
            trace.check("unexpected success", expected: false, actual: true)
        case .retained(let pending):
            retained = pending.guest
        case .absent(let error):
            pendingDetach = error is GuestStartup.DetachFailure
            if !pendingDetach && !(error is Problem) { throw error }
        }

        let failedTwice = scenario.cleanup != nil
        trace.check("injected failures", expected: failedTwice ? 2 : 1, actual: await guest.failures)
        trace.check("retained", expected: failedTwice, actual: retained != nil || pendingDetach)
        try #require((retained != nil) == (scenario.cleanup?.action == .stop))
        try #require(pendingDetach == (scenario.cleanup?.action == .detach))
        trace.check("call order", expected: true, actual: await guest.calls == scenario.expectedOrder)
        let ran = scenario.startup.action == .startProcess && scenario.startup.timing == .after
        trace.check("process start", expected: ran, actual: await guest.started)

        trace.mark("retirement")
        try await retained?.stop()
        if pendingDetach {
            try await startup.detach()
            try #require(await guest.calls == scenario.expectedOrder + [.detach])
        }
        trace.check("running", expected: false, actual: await guest.running)
        trace.check("published", expected: false, actual: await guest.published)
    }
}


private actor DirectoryNetwork: NetworkService {
    let client: NetworkBinding
    let server: NetworkBinding
    var loseReply = false
    private var rejectDetach = false
    func failBeforeDetach() { rejectDetach = true }
    var delay: (@Sendable () async -> Void)?
    func delayFirstReply(_ body: @escaping @Sendable () async -> Void) { delay = body }
    private var snapshot: NetworkSnapshot

    init() {
        let instance = InstanceID()
        func binding(_ service: String) -> NetworkBinding {
            NetworkBinding(
                Lease(
                    instance: instance,
                    owner: Owner(project: "demo", service: service),
                    links: [],
                    requests: []
                )
            )
        }
        client = binding("client")
        server = binding("server")
        snapshot = NetworkSnapshot(instance: instance)
    }

    func dropReply() { loseReply = true }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        switch command {
        case .activate(let binding):
            snapshot.sequence += 1
            let owner = binding.lease.owner
            snapshot.bindings[owner] = binding
            snapshot.leases[owner] = binding.lease
            snapshot.names[owner] = [:]
            if binding == server { snapshot.names[client.lease.owner] = ["server": "10.1.0.2"] }
            if let delay {
                self.delay = nil
                let first = snapshot
                await delay()
                return first
            }
        case .detach(let binding):
            guard binding == server else { throw Problem("Unexpected detach") }
            if rejectDetach {
                rejectDetach = false
                throw Problem("Detach not yet applied")
            }
            snapshot.sequence += 1
            snapshot.bindings[server.lease.owner] = nil
            snapshot.names[client.lease.owner] = [:]
            if loseReply { throw Problem("Lost detach reply") }
        case .inspect: break
        default: throw Problem("Unexpected network command")
        }
        return snapshot
    }
}

private actor GuestRecords {
    private(set) var contents = [String: String]()
    private(set) var writes = 0
    private var reject = false
    func failOnce() { reject = true }
    func write(_ records: [String: String]) throws {
        writes += 1
        if reject {
            reject = false
            throw Problem("Guest unavailable")
        }
        contents = records
    }
}

private actor DelayedDetach: NetworkService {
    let manager = FakeRuntime().networks
    private var delayed: NetworkBinding?

    func delay(_ binding: NetworkBinding) { delayed = binding }

    @discardableResult
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .detach(let binding) = command, binding == delayed {
            delayed = nil
            throw Problem("Detach not applied")
        }
        return try await manager.perform(command)
    }
}

extension RecoveryContractTests {
    @Test func anotherDepartureCannotClearAStaleGuestDirectory() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/secondDeparture"])
        let network = DelayedDetach()
        let directory = ServiceDirectory(network)
        let guest = GuestRecords()
        let server = Owner(project: "demo", service: "server")
        let other = Owner(project: "demo", service: "other")
        let change = NetworkChange(
            project: "demo",
            requests: [owner: connected.networks, server: connected.networks, other: connected.networks]
        )
        let prepared = try await network.perform(.prepare(change))
        func join(_ target: Owner) async throws -> HostsFile {
            let lease = try #require(prepared.leases[target])
            let binding = NetworkBinding(lease)
            let file = HostsFile(binding: binding) { records in
                if target == self.owner { try await guest.write(records) }
            }
            try await network.perform(.attach(binding))
            try await directory.join(file)
            return file
        }
        let client = try await join(owner)
        let a = try await join(server)
        let b = try await join(other)
        try await network.perform(.commit(change.id))
        try #require(await directory.pending.isEmpty)
        try #require(await guest.contents["server"] != nil)

        await network.delay(a.binding)
        await directory.leave(a)
        await directory.leave(b)
        try #require(await guest.contents["other"] == nil)
        try #require(await directory.pending == [owner: client.binding.id])

        try await network.perform(.detach(a.binding))
        try await directory.refresh(owner, binding: client.binding.id)
        try #require(await guest.contents["server"] == nil)
        try #require(await directory.pending.isEmpty)
        await directory.leave(client)
        try trial.finish(.passed)
    }

    @Test func lateActivationDoesNotReopenCompletedHostsDelivery() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/lateActivation"])
        let network = DirectoryNetwork()
        let directory = ServiceDirectory(network)
        let guest = GuestRecords()
        let client = HostsFile(binding: network.client) { try await guest.write($0) }
        let server = HostsFile(binding: network.server) { _ in }
        let held = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await network.delayFirstReply {
            held.continuation.finish()
            for await _ in resume.stream {}
        }
        let first = Task { try await directory.join(client) }
        for await _ in held.stream {}
        try await directory.join(server)
        resume.continuation.finish()
        try await first.value
        try #require(await guest.contents == ["server": "10.1.0.2"])
        try #require(await directory.pending.isEmpty)
        try trial.finish(.passed)
    }

    @Test func hostsStayPendingUntilThePeerActuallyDetaches() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/deferredDetach"])
        let network = DirectoryNetwork()
        let directory = ServiceDirectory(network)
        let guest = GuestRecords()
        let client = HostsFile(binding: network.client) { try await guest.write($0) }
        let server = HostsFile(binding: network.server) { _ in }
        try await directory.join(client)
        try await directory.join(server)

        let owner = network.client.lease.owner
        await network.failBeforeDetach()
        await directory.leave(server)
        try await directory.refresh(owner, binding: network.client.id)
        try #require(await guest.contents == ["server": "10.1.0.2"])
        try #require(await directory.pending == [owner: network.client.id])

        _ = try await network.perform(.detach(network.server))
        try await directory.refresh(owner, binding: network.client.id)
        try #require(await guest.contents.isEmpty)
        try #require(await directory.pending.isEmpty)
        try trial.finish(.passed)
    }

    @Test(arguments: [false, true])
    func hostsDeliverySurvivesDetachFailure(lostReply: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/\(lostReply)"])
        let network = DirectoryNetwork()
        let directory = ServiceDirectory(network)
        let guest = GuestRecords()
        let client = HostsFile(binding: network.client) { try await guest.write($0) }
        let server = HostsFile(binding: network.server) { _ in }
        try await directory.join(client)
        try await directory.join(server)
        try #require(await guest.contents == ["server": "10.1.0.2"])
        if lostReply { await network.dropReply() } else { await guest.failOnce() }
        await directory.leave(server)
        let owner = network.client.lease.owner
        let id = network.client.id
        try #require(await directory.pending == [owner: id])
        try await directory.refresh(owner, binding: UUID())
        try #require(await guest.contents == ["server": "10.1.0.2"])
        try await directory.refresh(owner, binding: id)
        try #require(await guest.contents.isEmpty)
        try #require(await directory.pending.isEmpty)
        try trial.finish(.passed)
    }
}

/// Delay one reply after application, then hold the successor before activation.
private actor HeldActivation: NetworkService {
    struct Gate: Sendable {
        let reached = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()

        func pause() async {
            reached.continuation.finish()
            for await _ in resume.stream {}
        }
    }

    let oldReply = Gate()
    let replacement = Gate()
    private let delayed: Owner
    private let successor: NetworkBinding
    private let network: NetworkManager

    init(delayed: Owner, successor: NetworkBinding, network: NetworkManager) {
        self.delayed = delayed
        self.successor = successor
        self.network = network
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .activate(successor) = command { await replacement.pause() }
        let result = try await network.perform(command)
        if case .activate(let binding) = command, binding.lease.owner == delayed {
            await oldReply.pause()
        }
        return result
    }
}

extension RecoveryContractTests {
    @Test(.timeLimit(.minutes(1))) func aLateDirectoryCannotWriteToAReplacement() async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/replacedRecipient"])
        let peer = FakeRuntime().networks
        let other = Owner(project: owner.project, service: "other")
        let observer = Owner(project: owner.project, service: "observer")
        let change = NetworkChange(
            project: owner.project,
            requests: [owner: connected.networks, other: connected.networks, observer: connected.networks]
        )
        let snapshot = try await peer.perform(.prepare(change))
        let lease = try #require(snapshot.leases[owner])
        let successor = NetworkBinding(lease)
        let network = HeldActivation(delayed: other, successor: successor, network: peer)
        let directory = ServiceDirectory(network)

        let original = HostsFile(binding: NetworkBinding(lease)) { _ in }
        _ = try await peer.perform(.attach(original.binding))
        try await directory.join(original)
        let witness = GuestRecords()
        let watching = HostsFile(binding: NetworkBinding(try #require(snapshot.leases[observer]))) {
            try await witness.write($0)
        }
        _ = try await peer.perform(.attach(watching.binding))
        try await directory.join(watching)
        try #require(await witness.contents[owner.service] != nil)

        let late = HostsFile(binding: NetworkBinding(try #require(snapshot.leases[other]))) { _ in }
        _ = try await peer.perform(.attach(late.binding))
        defer {
            network.oldReply.resume.continuation.finish()
            network.replacement.resume.continuation.finish()
        }
        let joining = Task { try await directory.join(late) }
        for await _ in network.oldReply.reached.stream {}

        await directory.leave(original)
        try #require(await witness.contents[owner.service] == nil)
        let completedWrites = await witness.writes
        let records = GuestRecords()
        let current = HostsFile(binding: successor) { try await records.write($0) }
        _ = try await peer.perform(.attach(successor))
        let replacing = Task { try await directory.join(current) }
        for await _ in network.replacement.reached.stream {}

        network.oldReply.resume.continuation.finish()
        try await joining.value
        try #require(await witness.writes == completedWrites)
        try #require(await records.writes == 0)
        try #require(await records.contents.isEmpty)
        try await #require(throws: Problem.self) { try await current.requireInstalled() }

        network.replacement.resume.continuation.finish()
        try await replacing.value
        try #require(await records.contents["other"] != nil)
        try #require(await witness.contents[owner.service] != nil)
        try #require(await directory.pending.isEmpty)
        try trial.finish(.passed)
    }
}


private actor ProcessObservation {
    private(set) var starts = 0
    private(set) var beforeStart = [[String: String]]()
    private(set) var committed = false

    func start(existing: [String: String], joining: [String: String], committed: Bool) {
        starts += 1
        beforeStart = [existing, joining]
        self.committed = committed
    }
}

extension RecoveryContractTests {
    enum NameDelivery: String, CaseIterable {
        case success, fileFailure, processFailure, removalFailure
    }

    @Test(arguments: NameDelivery.allCases)
    func namesFollowActivationBeforeApplicationPublication(_ scenario: NameDelivery) async throws {
        let trial = try Evidence.Trial(["boundary/executed/network/hosts/activation/\(scenario.rawValue)"])
        let network = FakeRuntime().networks
        let directory = ServiceDirectory(network)
        let client = GuestRecords()
        let initial = NetworkChange(
            project: owner.project,
            requests: [owner: [Attachment(lan, ip: "10.72.0.8")]]
        )
        let first = try await network.perform(.prepare(initial))
        let existing = HostsFile(binding: NetworkBinding(try #require(first.leases[owner]))) {
            try await client.write($0)
        }
        _ = try await network.perform(.attach(existing.binding))
        try await directory.join(existing)
        _ = try await network.perform(.commit(initial.id))

        let other = Owner(project: owner.project, service: "other")
        let change = NetworkChange(
            project: owner.project,
            requests: [other: [Attachment(lan, ip: "10.72.0.9")]]
        )
        let reserved = try await network.perform(.prepare(change))
        let server = GuestRecords()
        let file = HostsFile(binding: NetworkBinding(try #require(reserved.leases[other]))) {
            try await server.write($0)
        }
        let attached = try await network.perform(.attach(file.binding))
        let original = ["app": "10.72.0.8"]
        let shared = ["app": "10.72.0.8", "other": "10.72.0.9"]
        try #require(attached.names[other] == nil)
        try #require(attached.names[owner] == original)
        try #require(await client.contents == original)

        if scenario == .fileFailure { await server.failOnce() }
        let process = ProcessObservation()
        let startup = GuestStartup(
            create: {},
            installNames: { try await directory.join(file) },
            startProcess: {
                let state = try await network.perform(.inspect)
                await process.start(
                    existing: client.contents,
                    joining: server.contents,
                    committed: state.transactions[change.id] == nil
                )
                if scenario == .removalFailure { await client.failOnce() }
                if scenario != .success { throw Problem("Process start rejected") }
            },
            stop: {},
            detach: { await directory.leave(file) }
        )
        let result = await GuestStartup.launch {
            (startup, FakeGuest(disk: home, detach: {}))
        } onPreparationFailure: {
            Issue.record("Unexpected preparation failure")
        }

        if scenario == .fileFailure {
            try #require(await process.starts == 0)
        } else {
            try #require(await process.starts == 1)
            try #require(await process.beforeStart == [shared, shared])
            try #require(await !process.committed)
        }

        switch (scenario, result) {
        case (.success, .running):
            _ = try await network.perform(.commit(change.id))
            try #require(await client.contents == shared)
            await directory.leave(file)
        case (.fileFailure, .absent), (.processFailure, .absent), (.removalFailure, .absent):
            let stopped = try await network.perform(.inspect)
            try #require(stopped.bindings[other] == nil && stopped.bindings[owner] == existing.binding)
            _ = try await network.perform(.abort(change.id))
        default:
            throw Problem("Unexpected startup outcome")
        }

        if scenario == .removalFailure {
            try #require(await client.contents == shared)
            try #require(await directory.pending == [owner: existing.binding.id])
            try await directory.refresh(owner, binding: existing.binding.id)
        }
        try #require(await client.contents == original)
        try #require(await directory.pending.isEmpty)
        await directory.leave(existing)
        try trial.finish(.passed)
    }
}
