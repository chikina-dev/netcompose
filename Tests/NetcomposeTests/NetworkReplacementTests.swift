import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import TestModel
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private actor ReplacedService: NetworkService {
    private var current = FakeRuntime().networks
    private var prior: Generation?
    private var disconnected = false
    private var denied = false
    private let input: NetworkReplacement
    private(set) var failures = 0
    private(set) var rejections = 0
    private(set) var deniedRequests = 0

    init(_ input: NetworkReplacement) { self.input = input }

    func replace() async throws {
        prior = try await current.perform(.inspect).session
        current = FakeRuntime().networks
        disconnected = true
        denied = true
        try await deliver(at: .beforeReconnect)
    }

    func deliver(at arrival: NetworkReplacement.Arrival) async throws {
        guard input.arrival == arrival else { return }
        do {
            _ = try await current.receive(.declare("demo", []), session: prior)
        } catch let issue as Problem where issue.description == "Expired network request" {
            rejections += 1
        }
    }

    func allowReservations() { denied = false }

    func reconnect() async throws -> NetworkSnapshot {
        if failures == 0, input.interrupted == .before {
            failures += 1
            throw Problem("Reconnect not delivered")
        }
        try await deliver(at: .duringReconnect)
        disconnected = false
        let result = try await current.perform(.inspect)
        try await deliver(at: .afterReconnect)
        if failures == 0, input.interrupted == .after {
            failures += 1
            throw Problem("Reconnect reply lost")
        }
        return result
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        guard !disconnected else { throw Problem("Network service restarted") }
        if case .acquire = command, denied {
            deniedRequests += 1
            throw HostUnavailable("Fixed subnet still held by host")
        }
        return try await current.perform(command)
    }
}

extension RecoveryContractTests {
    @Test(arguments: NetworkReplacement.required)
    func fixedSubnetAfterNetworkReplacement(_ input: NetworkReplacement) async throws {
        try await RecordedScenario.replacement(input).verify()
    }

    func runReplacement(_ input: NetworkReplacement, trace: inout RecordedTrace) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let network = ReplacedService(input)
        let runtime = FakeRuntime(networkService: network)
        let daemon = try await setup(runtime, clock: ManualClock())
        let ip = "10.72.0.72"
        let service = Spec(image: image, command: ["run"], networks: [Attachment(lan, ip: ip)])
        let workspace = await daemon.workspace(owner.project)
        _ = try await workspace.run(.up, specs: ["app": service], selected: [])
        let app = try await workspace.existing("app")
        let old = try await network.perform(.inspect)
        let all = Daemon.Reconciliation.networkChanged

        try await network.replace()
        trace.mark("live")
        trace.check("blocked", expected: true, actual: await daemon.reconcile(all).code != 0)
        trace.check("running", expected: true, actual: await app.state == .running)
        trace.check("launches", expected: 1, actual: await runtime.launchRequests)
        let stop = await daemon.handle(request(.project(.stop, nil, ["app"])))
        trace.check("stop", expected: 2, actual: Int(stop.code))
        if input.interrupted != nil {
            trace.mark("reconnect")
            trace.check("lost", expected: true, actual: await daemon.reconcile(all).code != 0)
        }

        trace.mark("blocked")
        let reconnected = await daemon.reconcile(all)
        trace.check("stopped without host", expected: 0, actual: Int(reconnected.code))
        trace.check("no allocation", expected: 0, actual: await network.deniedRequests)
        let result = await daemon.handle(request(.project(.start, nil, ["app"])))
        trace.check("rejected", expected: 1, actual: Int(result.code))
        trace.check("reason", expected: true, actual: result.stderr.contains("Fixed subnet"))
        trace.check("injected", expected: input.interrupted == nil ? 0 : 1, actual: await network.failures)
        trace.check("denied", expected: 1, actual: await network.deniedRequests)
        trace.check("stopped", expected: true, actual: await app.state == .stopped)
        trace.check("leases", expected: 0, actual: try await network.perform(.inspect).leases.count)

        await network.allowReservations()
        let repair = await daemon.reconcile(all)
        trace.mark("available")
        trace.check("recovered", expected: 0, actual: Int(repair.code))
        trace.check("stopped", expected: true, actual: await app.state == .stopped)
        let start = await daemon.handle(request(.project(.start, nil, ["app"])))
        trace.check("started", expected: 0, actual: Int(start.code))
        let current = try await network.perform(.inspect)
        try await network.deliver(at: .afterStart)
        trace.check("stale rejected", expected: 1, actual: await network.rejections)
        trace.check("new instance", expected: true, actual: old.instance != current.instance)
        trace.check("fixed", expected: true, actual: current.leases[owner]?.links.first?.ip == ip)
        trace.check("launches", expected: 2, actual: await runtime.launchRequests)
        let again = await daemon.reconcile(all)
        trace.check("repeat", expected: 0, actual: Int(again.code))
        let final = try await network.perform(.inspect)
        trace.check("stable", expected: true, actual: final.bindings == current.bindings)
        try await daemon.shutdown()
    }
}


/// Inspection can succeed before this client holds a session, just as on XPC.
private actor SessionPeer: NetworkService {
    enum Fault: CaseIterable, Sendable { case firstInspection, reconnectReply, handoffReply }

    private var manager = FakeRuntime().networks
    private var authorized: Generation?
    private var disconnected = false
    private var fault: Fault?
    private(set) var handoffs = [SessionHandoff]()

    private var replaceOnCommit = false

    init(_ fault: Fault? = nil) { self.fault = fault }

    func interruptDeletion() { replaceOnCommit = true }

    func leaveBuilderRegistration(_ link: Domain.Attachment) async throws {
        _ = try await manager.registerBuilder(BuilderID(), link: link)
    }

    func replace() {
        manager = FakeRuntime().networks
        disconnected = authorized != nil
    }

    func reconnect() async throws -> NetworkSnapshot {
        disconnected = false
        authorized = nil
        let state = try await manager.perform(.inspect)
        if fault == .reconnectReply {
            fault = nil
            throw Problem("Lost reconnect reply")
        }
        return state
    }

    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if replaceOnCommit, case .commit = command {
            replaceOnCommit = false
            replace()
        }
        guard !disconnected else { throw Problem("Replaced network service") }
        switch command {
        case .inspect:
            if fault == .firstInspection {
                fault = nil
                throw Problem("Startup inspection unavailable")
            }
            return try await manager.perform(.inspect)
        case .handoff(let request):
            handoffs.append(request)
            let state = try await manager.receive(command, session: request.previous)
            if fault == .handoffReply {
                fault = nil
                throw Problem("Lost handoff reply")
            }
            authorized = state.session
            return state
        default:
            guard let authorized else { throw Problem("Network handoff pending") }
            return try await manager.receive(command, session: authorized)
        }
    }
}


extension RecoveryContractTests {
    @Test func durableScanReopensTheSessionForLocalPublication() async throws {
        let peer = SessionPeer()
        try await checkLocalPublication(peer, rule: "localSession") { await peer.replace() }
    }

    @Test func offlinePublicationNeedsOnlyLocalProof() async throws {
        let peer = InterruptedNetwork()
        try await checkLocalPublication(peer, rule: "offlinePublication") { await peer.interrupt(.offline) }
    }

    private func checkLocalPublication(
        _ peer: any NetworkService,
        rule: String,
        disconnect: () async -> Void
    ) async throws {
        let trial = try Evidence.Trial(["boundary/executed/continuity/\(rule)"])
        defer { try? FileManager.default.removeItem(at: home) }
        let runtime = FakeRuntime(networkService: peer)
        let clock = ManualClock(deliverAlarms: false)
        let daemon = try await setup(runtime, clock: clock)
        let up = await daemon.handle(request(.project(.up, ["worker": offline], [])))
        try #require(up.code == 0)
        let stop = await daemon.handle(request(.project(.stop, nil, ["worker"])))
        try #require(stop.code == 0)
        let file = try ContainerFiles(home: home, project: owner.project, service: "worker")
        try file.db.update {
            try $0.execute(
                """
                CREATE TRIGGER no_publication BEFORE UPDATE OF published ON operation_participants
                WHEN OLD.service='worker' BEGIN SELECT RAISE(ABORT,'publication unavailable'); END
                """
            )
        }
        let pending = await daemon.handle(request(.project(.start, nil, ["worker"])))
        let id = try #require(pending.operationID)
        try #require(pending.code == 2)
        try #require(try file.pendingOperation()?.committed == true)
        let count = await runtime.launchRequests

        try file.db.update { try $0.execute("DROP TRIGGER no_publication") }
        await disconnect()
        for _ in 0..<3 {
            clock.advance(by: .seconds(30))
            for key in await daemon.discoverWork(.durable) { _ = await daemon.review(key) }
        }
        try #require(try LocalStorage(home: home).result(id)?.outcomes == ["worker": .achieved])
        try #require(try file.pendingOperations().isEmpty)
        try #require(await runtime.launchRequests == count)
        if let peer = peer as? InterruptedNetwork { await peer.interrupt(nil) }
        try await daemon.shutdown()
        try trial.finish(.passed)
    }

    @Test func automaticRestartAfterReplacementUsesOnlyTheRecoveredSession() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = ManualClock()
        let peer = SessionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await makeDaemon(runtime, clock: clock)
        try await daemon.restore(StartupCleanup.run(in: home))
        let spec = Spec(image: image, command: ["run"], restart: .always, networks: connected.networks)
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": spec], selected: [])
        let app = try await project.existing(owner.service)
        let before = try await peer.perform(.inspect)
        let original = try #require(await runtime.current)
        await original.exit(1)
        try await clock.waitForAlarm(in: .milliseconds(100))
        await peer.replace()
        await runtime.pauseNextLaunch()
        clock.advance(by: .milliseconds(100))

        try await runtime.waitForLaunch()
        let recovered = try await peer.perform(.inspect)
        await runtime.resumeLaunch()
        try await Controller.withMutations([app]) { _ in }
        #expect(before.instance != recovered.instance)
        #expect(await peer.handoffs.count == 2)
        #expect(recovered.leases[owner]?.instance == recovered.instance)
        #expect(await runtime.launches == 2)
        #expect(await app.state == .running)
        try await daemon.shutdown()
    }


    @Test func networkAdmissionRequiresAnExplicitHandoff() {
        let phases: [NetworkAdmission] = [
            .ready(NetworkEpoch(NetworkSnapshot(instance: InstanceID()))), .pending(nil),
        ]
        #expect(Set(phases.map(\.kind)) == Set(NetworkAdmission.Kind.allCases))
        #expect(phases.map(\.requiresHandoff) == [false, true])
    }

    @Test(arguments: SessionPeer.Fault.allCases)
    fileprivate func newProjectNeedsAnAuthorizedSession(_ fault: SessionPeer.Fault) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SessionPeer(fault)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await makeDaemon(runtime)
        try await daemon.restore(StartupCleanup.run(in: home))
        let definition = ProjectSpec(name: owner.project, services: [owner.service: connected])
        let command = request(.up(definition, selected: [], build: false))

        if fault == .reconnectReply {
            await peer.replace()
            let failed = await daemon.handle(command)
            #expect(failed.code != 0)
            #expect(await runtime.launchRequests == 0)
        }
        #expect(await daemon.needsNetworkReset)
        let result = await daemon.handle(command)
        try #require(result.code == 0, "\(result.stderr)")
        #expect(await !daemon.needsNetworkReset)
        #expect(await runtime.launchRequests == 1)
        let handoffs = await peer.handoffs
        switch fault {
        case .firstInspection: #expect(handoffs.count == 1)
        case .handoffReply:
            try #require(handoffs.count == 2)
            #expect(handoffs[0] == handoffs[1])
        case .reconnectReply:
            try #require(handoffs.count == 2)
            #expect(handoffs[0].instance != handoffs[1].instance)
        }
        try await daemon.shutdown()
    }

    @Test func serviceChangeInvalidatesAnUnacknowledgedHandoff() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SessionPeer(.handoffReply)
        let daemon = try await makeDaemon(FakeRuntime(networkService: peer))
        try await daemon.restore(StartupCleanup.run(in: home))
        await peer.replace()
        let result = await daemon.handle(request(.project(.up, ["app": connected], [])))
        try #require(result.code == 0, "\(result.stderr)")
        let handoffs = await peer.handoffs
        try #require(handoffs.count == 2)
        #expect(handoffs[0].instance != handoffs[1].instance)
        try await daemon.shutdown()
    }
}


extension RecoveryContractTests {
    @Test func pendingDeletionReconnectsBeforeProjectRepair() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SessionPeer()
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await makeDaemon(runtime, clock: ManualClock())
        try await daemon.restore(StartupCleanup.run(in: home))
        let project = await daemon.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        _ = try await project.run(.stop, selected: [])
        let files = try ContainerFiles(home: home, project: owner.project, service: owner.service)

        await peer.interruptDeletion()
        let down = request(.project(.down, nil, []))
        let interrupted = await daemon.handle(down)
        try #require(interrupted.code == 2)
        try #require(try files.pendingOperations().first?.committed == true)

        let retry = await daemon.handle(down)
        #expect(retry.code == 0, "\(retry.stderr)")
        #expect(try files.pendingOperations().isEmpty)
        #expect(try files.inspect().kind == .absent)
        #expect(await peer.handoffs.count == 2)
        #expect(await runtime.launchRequests == 1)
        try await daemon.shutdown()
    }

    @Test func imageOnlyCommandReacquiresSessionWithoutLaunchingServices() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let peer = SessionPeer(.firstInspection)
        let runtime = FakeRuntime(networkService: peer)
        let daemon = try await makeDaemon(runtime)
        try await daemon.restore(StartupCleanup.run(in: home))
        let spec = ProjectSpec(name: owner.project, services: ["app": connected])
        let build = request(.prepareImages(spec, .build(noCache: false), selected: []))
        let pull = request(.prepareImages(spec, .pull, selected: []))
        #expect(build.needsImageNetwork)
        #expect(pull.needsImageNetwork)

        let result = await daemon.handle(build)
        #expect(result.code == 0, "\(result.stderr)")
        #expect(await peer.handoffs.count == 1)
        #expect(await !daemon.needsNetworkReset)
        #expect(await runtime.launchRequests == 0)
        try await daemon.shutdown()
    }

    @Test func oldBuilderIsRetiredBeforeProjectStartReopensAdmission() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let initial = try await setup(FakeRuntime())
        let project = await initial.workspace(owner.project)
        _ = try await project.run(.up, specs: ["app": connected], selected: [])
        _ = try await project.run(.stop, selected: [])
        try await initial.shutdown()

        let link = Attachment(NetworkConfig(name: "builder", subnet: "10.72.2.0/24"))
        let peer = SessionPeer(.firstInspection)
        try await peer.leaveBuilderRegistration(link)
        let daemon = Daemon(
            home: home,
            runtime: FakeRuntime(networkService: peer),
            catalog: await initial.catalog
        )
        try await daemon.restore(StartupCleanup.run(in: home))
        try #require(await daemon.needsNetworkReset)
        let result = await daemon.handle(request(.project(.start, nil, ["app"])))
        try #require(result.code == 0, "\(result.stderr)")
        #expect(await !daemon.needsNetworkReset)
        let session = try await peer.perform(.inspect)
        #expect(session.registrations[.builder] == nil)
        let id = BuilderID()
        _ = try await peer.registerBuilder(id, link: link)
        try await peer.unregisterBuilder(id)
        try await daemon.shutdown()
    }
}
