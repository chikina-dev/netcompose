import Domain
import Foundation
import LocalAPI
import NetworkAPI
import Networking
import Session
import TestSupport
import Testing

@testable import Application
@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator
@testable import Persistence

private typealias Scope = DaemonVerificationScope


@Test func closedQueueCannotLeaveALateSubscriber() async throws {
    let trial = try Evidence.Trial(["boundary/executed/convergence/closedQueue"])
    let fixture = RecoveryContractTests()
    defer { try? FileManager.default.removeItem(at: fixture.home) }
    let daemon = try await fixture.makeDaemon(FakeRuntime())
    let request = fixture.request(.project(.up, ["app": fixture.offline], []))
    let store = LocalStorage(home: fixture.home)
    let scope = OperationScope(
        id: OperationID(),
        command: CommandPreparation(request, action: .up),
        ticket: try ProjectTicket(request, in: store),
        now: ContinuousClock.now
    )
    defer { scope.finish() }
    let ticket = RequestTicket(input: request, operation: scope)
    var queue = ProjectQueue()
    var inbox = OperationInbox()
    queue.close()
    inbox.close()
    let subscription = queue.submit(ticket, inbox: &inbox, journal: store)
    try #require(subscription == nil)
    try #require(inbox.waiting.isEmpty && queue.queued.isEmpty)
    try await daemon.shutdown()
    try trial.finish(.passed)
}
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery


@Suite(.timeLimit(.minutes(1)))
struct DaemonLifecycleTests {
    @Test func exploreAdmission() throws {
        try Scope.verifyExploration(
            from: [.starting],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: { step in
                var state = step.state
                switch Scope.expected(state, step.input) {
                case .deny:
                    guard !state.apply(step.input) else { throw Problem("Unexpected admission") }
                case .allow:
                    guard state.apply(step.input) else { throw Problem("Unexpected rejection") }
                case .write(let effect, let next):
                    guard state.decide(step.input) == .perform(effect) else { throw Problem("Wrong effect") }
                    var probe = EffectProbe(effect, delivery: step.outcome)
                    do {
                        try probe.perform(effect) {
                            guard state.apply(step.input), state == next else { throw Problem("Wrong state") }
                        }
                    } catch is EffectProbe<Effect>.Interrupted {}
                    guard probe.reached else { throw Problem("Missing admission effect") }
                }
                return state
            }
        )
    }


    @Test(arguments: Effect.allCases, Delivery.allCases)
    fileprivate func interruptedTransition(_ effect: Effect, _ delivery: Delivery) async throws {
        let trial = try Evidence.Trial([Scope.contract(effect, delivery)])
        for prior in DaemonLifecycle.allCases {
            guard DaemonLifecycle.Input.allCases.contains(where: { prior.decide($0) == .perform(effect) })
            else { continue }
            try await interrupt(effect, delivery, from: prior)
        }
        try trial.finish(.passed)
        if delivery != .success { try Evidence.Trial([Scope.recovery(effect, delivery)]).finish(.passed) }
    }

    private func interrupt(_ effect: Effect, _ delivery: Delivery, from prior: DaemonLifecycle) async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.makeDaemon(FakeRuntime())
        if prior != .starting { try await daemon.restore([:]) }
        if prior == .draining { await daemon.beginShutdown() }
        try #require(await daemon.lifecycle == prior)

        if delivery != .before {
            switch effect {
            case .open: try await daemon.restore([:])
            case .close: await daemon.beginShutdown()
            case .finish: try await daemon.shutdown()
            }
        }
        let expected = Scope.reopened(prior, after: effect, delivery: delivery)
        try #require(await daemon.lifecycle == expected)
        let status = await daemon.handle(fixture.request(.status))
        try #require((status.code == 0) == (expected == .serving))

        for _ in 0..<2 {
            try await daemon.shutdown()
            try #require(await daemon.lifecycle == .stopped)
            try #require(await daemon.handle(fixture.request(.status)).code != 0)
            try #require(await daemon.homeAvailable)
        }
        await #expect(throws: Problem.self) { try await daemon.restore([:]) }
    }

    @Test func startupCannotReopenAdmissionAfterShutdown() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let peer = StartupPeer()
        let daemon = try await fixture.makeDaemon(FakeRuntime(networkService: peer))
        let boot = Task { try await daemon.restore([:]) }
        await peer.pause.wait()
        #expect(await daemon.lifecycle == .starting)
        #expect(await daemon.handle(fixture.request(.status)).code != 0)
        await #expect(throws: Problem.self) { try await daemon.restore([:]) }

        await daemon.beginShutdown()
        let stopped = Task { try await daemon.shutdown() }
        #expect(await daemon.lifecycle == .draining)
        await peer.pause.release()
        await #expect(throws: CancellationError.self) { try await boot.value }
        try await stopped.value
        #expect(await daemon.lifecycle == .stopped)
        #expect(await peer.handoffs == 0)
    }

    @Test func closingReleasesQueuedCommandsButWaitsForTheHolder() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.setup(FakeRuntime())
        try #require(await daemon.enter(.images))
        let project = Resource.project("demo")
        let waiting = Task { await daemon.enter([project, .images], action: .up, cancellable: true) }
        let end = ContinuousClock.now + .seconds(5)
        while await !daemon.isBusy(project) {
            try #require(ContinuousClock.now < end)
            await Task.yield()
        }
        await daemon.beginShutdown()
        let drain = Task { try await daemon.shutdown() }
        #expect(await !waiting.value)
        #expect(await !daemon.enter(.project("another")))
        #expect(await daemon.lifecycle == .draining)
        await daemon.leave(.images)
        try await drain.value
        #expect(await daemon.homeAvailable)
    }

    @Test func cancelledTaskCannotUnregisterAReplacement() async throws {
        let scope = TaskScope()
        let first = Pause()
        let second = Pause()
        let old = try #require(scope.track { await first.hold() })
        await first.wait()
        old.cancel()
        let current = try #require(scope.track { await second.hold() })
        await second.wait()
        await first.release()
        await old.value
        #expect(!current.isCancelled)
        scope.close()
        #expect(current.isCancelled)
        #expect(scope.track {} == nil)
        await second.release()
        await scope.drain()
    }

    @Test func stopCanCancelAQueuedStartWithoutWaitingForTheImageWriter() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let runtime = FakeRuntime()
        let daemon = try await fixture.setup(runtime)
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        try #require(await daemon.enter(.images))
        let request = fixture.request(.project(.up, ["app": fixture.offline], []))
        let queued = Task { await daemon.handle(request) }
        let end = ContinuousClock.now + .seconds(5)
        while await !daemon.isBusy(.project("demo")) {
            try #require(ContinuousClock.now < end)
            await Task.yield()
        }
        let stop = await daemon.handle(fixture.request(.project(.stop, nil, ["app"])))
        #expect(stop.code == 0)
        #expect(await queued.value.code != 0)
        #expect(await daemon.isBusy(.images))
        #expect(try await project.existing("app").state == .stopped)
        #expect(await runtime.launchRequests == 1)
        await daemon.leave(.images)
        try await daemon.shutdown()
    }

    @Test func projectRecoveryChecksPortsAgainstOtherProjects() {
        var admission = Admission()
        let port = "127.0.0.1:8080/tcp"
        let active = Resource.project("other", ports: [port])
        let claim = admission.claim([active], action: .up)
        #expect(claim)
        let conflict = admission.beginRecovery(.projects(["demo"], ports: [port]))
        #expect(!conflict)
        let independent = admission.beginRecovery(.projects(["demo"], ports: ["127.0.0.1:8081/tcp"]))
        #expect(independent)
        #expect(throws: Problem.self) { try admission.requireExclusiveAccess(holding: []) }
        admission.finishRecovery()
        admission.release([active])
        #expect(admission.idle)
    }

    @Test func shutdownDisconnectsAnActiveLogFollower() async throws {
        let fixture = RecoveryContractTests()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let daemon = try await fixture.setup(FakeRuntime())
        let project = await daemon.workspace("demo")
        _ = try await project.run(.up, specs: ["app": fixture.offline], selected: [])
        let file = try ContainerFiles(home: fixture.home, project: "demo", service: "app")
        let message = Data("log".utf8)
        try message.write(to: file.directory.appendingPathComponent("stdout.log"))
        try Data().write(to: file.directory.appendingPathComponent("stderr.log"))
        let ready = AsyncStream<Data>.makeStream()
        let io = SessionIO { data, _ in
            ready.continuation.yield(data)
            ready.continuation.finish()
        }
        let request = fixture.request(.logs(["app"], follow: true, attached: false))
        let stream = Task { await daemon.endpoint.streams.stream(request, io: io) }
        var messages = ready.stream.makeAsyncIterator()
        try #require(await messages.next() == message)
        try await daemon.shutdown()
        #expect(io.disconnected)
        #expect(await stream.value == 0)
        #expect(await daemon.lifecycle == .stopped)
    }

    @Test func recoveryRejectsCyclesStallsAndOutOfOrderResults() throws {
        var plan = RecoveryCoordinator(.session)
        try plan.record(.waiting(.handoff), for: .session)
        #expect(throws: Problem.self) { try plan.record(.waiting(.session), for: .handoff) }
        #expect(throws: Problem.self) { try plan.record(.settled, for: .session) }
        try plan.record(.waiting(.exclusiveAccess), for: .handoff)
        try plan.record(.settled, for: .exclusiveAccess)
        #expect(throws: Problem.self) { try plan.record(.waiting(.exclusiveAccess), for: .handoff) }
        #expect(throws: CancellationError.self) {
            try plan.record(.blocked(CancellationError()), for: .handoff)
        }
        try plan.record(.settled, for: .handoff)
        try plan.record(.settled, for: .session)
        #expect(plan.next == nil)
    }
}


/// The held call intentionally ignores cancellation, like an already sent IPC request.
private actor Pause {
    private let entered = AsyncStream<Void>.makeStream()
    private var pending: CheckedContinuation<Void, Never>?

    func wait() async { for await _ in entered.stream {} }
    func hold() async {
        await withCheckedContinuation {
            pending = $0
            entered.continuation.finish()
        }
    }
    func release() {
        pending?.resume()
        pending = nil
    }
}

private actor StartupPeer: NetworkService {
    nonisolated let pause = Pause()
    private let manager = FakeRuntime().networks
    private(set) var handoffs = 0
    func perform(_ command: NetworkCommand) async throws -> NetworkSnapshot {
        if case .inspect = command { await pause.hold() }
        if case .handoff = command { handoffs += 1 }
        return try await manager.perform(command)
    }
}
