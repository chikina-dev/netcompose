import Domain
import Foundation
import NetworkAPI
import TestSupport
import Testing

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

private typealias Scope = RuntimeVerificationScope
private typealias Effect = Scope.Effect
private typealias Delivery = Scope.Delivery

private struct Edge: Hashable {
    let state: RuntimeLifecycle
    let input: RuntimeLifecycle.Input
    let outcome: Delivery
}


struct ContainerRuntimeTests {
    @Test func exploreEveryDeclaredEdge() async throws {
        var destinations = [Edge: RuntimeLifecycle]()
        for state in RuntimeLifecycle.allCases {
            for input in RuntimeLifecycle.Input.allCases {
                guard case .write(let effect, _) = Scope.expected(state, input) else { continue }
                for delivery in Delivery.allCases {
                    let edge = Edge(state: state, input: input, outcome: delivery)
                    destinations[edge] = try await exercise(edge, effect: effect)
                }
            }
        }

        try Scope.verifyExploration(
            from: [.empty],
            decision: { state, input in
                switch state.decide(input) {
                case .allow: .allow
                case .reject: .deny
                case .perform(let effect): .write(effect)
                }
            },
            verify: { step in
                let edge = Edge(state: step.state, input: step.input, outcome: step.outcome)
                switch (Scope.expected(step.state, step.input), step.state.decide(step.input)) {
                case (.deny, .reject), (.allow, .allow): return step.state
                case (.write(let operation, let next), .perform(let actual)) where actual == operation:
                    let expected =
                        step.outcome == .success
                        ? next : Scope.reopened(step.state, after: operation, delivery: step.outcome)
                    guard destinations[edge] == expected else { throw Problem("Unexpected runtime state") }
                    return expected
                default: throw Problem("Unexpected VM authority")
                }
            }
        )
    }

    private func exercise(_ edge: Edge, effect: Effect) async throws -> RuntimeLifecycle {
        let fixture = RuntimeFixture()
        let driver = fixture.driver
        let evidence = try Evidence.Trial([Scope.contract(effect, edge.outcome)])
        let session: RuntimeSession?

        if effect == .launch {
            await driver.inject(effect, edge.outcome)
            switch (try await fixture.launch(), edge.outcome) {
            case (.running(let active, _), .success):
                session = active
                let code = try await active.execute(["true"], mode: .detached)
                try #require(code == 0)
            case (.absent(let proof, _), .before):
                try #require(proof.generation == fixture.generation)
                session = nil
            case (.blocked(let retained, _), .after):
                try #require(retained.generation == fixture.generation)
                guard case .unconfirmed = retained.observation.current else {
                    throw Problem("An incomplete launch cannot be live")
                }
                session = retained
            default: throw Problem("Unexpected launch result")
            }
        } else {
            let (active, events) = try await fixture.start()
            session = active
            if edge.state == .blocked {
                await driver.rejectNextStop()
                await #expect(throws: Problem.self) { _ = try await active.retire() }
            }
            try #require(await fixture.runtime.state == edge.state)
            await driver.inject(effect, edge.outcome)

            if edge.input == .exit {
                await driver.exit(17)
                var iterator = events.makeAsyncIterator()
                switch (await iterator.next(), edge.outcome) {
                case (.exited(let proof), .success):
                    try #require(proof.generation == fixture.generation && proof.exit?.code == 17)
                case (.blocked(let owner, _), .before), (.blocked(let owner, _), .after):
                    try #require(owner == fixture.generation)
                default: throw Problem("Unconfirmed exit reported as stopped")
                }
                try #require(await iterator.next() == nil)
            } else if edge.outcome == .success {
                let proof = try await active.retire()
                try #require(proof.generation == fixture.generation)
            } else {
                await #expect(throws: (any Error).self) { _ = try await active.retire() }
            }
        }

        let state = await fixture.runtime.state
        try #require(await driver.reached)
        try #require(await driver.applied == (edge.outcome != .before))
        try #require(state == Scope.reopened(edge.state, after: effect, delivery: edge.outcome))
        try await fixture.checkExclusion(session, in: state)
        try evidence.finish(.passed)

        if let session {
            let receipt = try await session.retire()
            try #require(receipt.generation == fixture.generation)
            if edge.input == .exit { try #require(receipt.exit?.code == 17) }
            let count = await driver.stops
            _ = try await session.retire()
            try #require(await driver.stops == count)
        } else {
            let (replacement, _) = try await fixture.start(binding: offlineBinding())
            _ = try await replacement.retire()
        }
        try #require(await fixture.runtime.state == .empty)
        try #require(await !driver.live)
        if edge.outcome != .success {
            try Evidence.Trial([Scope.recovery(effect, edge.outcome)]).finish(.passed)
        }
        return state
    }


    @Test func secondLaunchCannotEnterWhileTheFactoryIsSuspended() async throws {
        let fixture = RuntimeFixture()
        let factory = FakeRuntime()
        let runtime = ContainerRuntime(container: fixture.record.id, factory: factory, clock: fixture.clock)
        await factory.pauseNextLaunch()
        let first = Task { try await fixture.launch(on: runtime) }
        try await factory.waitForLaunch()

        #expect(await runtime.state == .blocked)
        await #expect(throws: Problem.self) {
            _ = try await fixture.launch(on: runtime, binding: offlineBinding())
        }
        #expect(await factory.launchRequests == 1)
        first.cancel()
        await factory.resumeLaunch()

        guard case .absent(let receipt, let cause) = try await first.value else {
            throw Problem("Cancelled creation left an unconfirmed VM")
        }
        #expect(cause is CancellationError)
        #expect(receipt.generation == fixture.generation)
        #expect(await runtime.state == .empty)
        #expect(await factory.launches == 0)
    }

    @Test func wrongContainerOrBindingCannotReachTheFactory() async throws {
        let fixture = RuntimeFixture()
        let foreign = RuntimeFixture()
        await #expect(throws: Problem.self) { _ = try await fixture.launch(on: foreign.runtime) }
        await #expect(throws: Problem.self) {
            var controller = ControllerLifecycle(.available(fixture.record))
            let permission = try controller.reserve(UUID())
            _ = try await fixture.runtime.start(
                controller.dispatch(permission, binding: fixture.binding),
                binding: fixture.binding
            )
        }
        #expect(await fixture.driver.launches == 0)
        #expect(await foreign.driver.launches == 0)
    }

    @Test func cancellationAfterCreationStillOwnsCleanup() async throws {
        let fixture = RuntimeFixture()
        await fixture.driver.cancelAfterCreation()
        let task = Task { try await fixture.launch() }
        guard case .blocked(let owner, _) = try await task.value else { throw Problem("Lost VM") }
        #expect(await fixture.driver.live)
        #expect(await fixture.runtime.state == .blocked)
        let proof = try await owner.retire()
        #expect(proof.generation == fixture.generation)
        #expect(await !fixture.driver.live)
    }

    @Test(arguments: [false, true])
    func retirementKeepsAnExitObservedWhileBlocked(failedFirst: Bool) async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/lateExit/\(failedFirst)"])
        let fixture = RuntimeFixture()
        let (owner, events) = try await fixture.start()
        let stop: Task<StoppedVM, Error>?
        if failedFirst {
            await fixture.driver.rejectNextStop()
            await #expect(throws: Problem.self) { try await owner.retire() }
            stop = nil
        } else {
            await fixture.driver.pauseStop()
            stop = Task { try await owner.retire() }
            await fixture.driver.waitUntilStopping()
        }

        let observed = fixture.clock.now
        await fixture.driver.exit(23)
        for await _ in events { Issue.record("A second owner claimed the same retirement") }
        fixture.clock.advance(by: .seconds(8))
        await fixture.driver.resumeStop()

        let receipt = try await owner.retire()
        try #require(receipt.exit?.generation == owner.id)
        try #require(receipt.exit?.endedAt == observed)
        try #require(receipt.exit?.code == 23)
        if let stop { try #require(try await stop.value.exit?.endedAt == observed) }
        try #require(await fixture.driver.stops == (failedFirst ? 2 : 1))
        try trial.finish(.passed)
    }

    @Test func retirementWaitsForTheGuestResultAfterStopReturns() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/afterStop"])
        let fixture = RuntimeFixture()
        let (owner, _) = try await fixture.start()
        await fixture.driver.deferExitUntilAfterStop()
        let retirement = Task { try await owner.retire() }
        try await LifecycleRegressionTests().waitFor("stop completed") { await !fixture.driver.live }
        fixture.clock.advance(by: .seconds(7))
        let observed = fixture.clock.now
        await fixture.driver.exit(23)
        let receipt = try await retirement.value
        try #require(receipt.exit?.generation == owner.id)
        try #require(receipt.exit?.code == 23)
        try #require(receipt.exit?.endedAt == observed)
        try #require(await fixture.driver.stops == 1)
        try trial.finish(.passed)
    }

    @Test func lateTerminationAndLostNotificationUseTheSameEvidence() async throws {
        let trial = try Evidence.Trial(["boundary/executed/retirement/retainedExit"])
        let fixture = RuntimeFixture()
        let (owner, _) = try await fixture.start()
        await fixture.driver.exit(23)
        try await LifecycleRegressionTests().waitFor("retained VM outcome") {
            owner.observation.result != nil
        }
        guard case .exited(let receipt) = owner.observation.result else { throw Problem("Missing exit") }
        try #require(receipt.generation == owner.generation && receipt.exit?.code == 23)
        try #require(try await owner.retire().exit?.code == 23)
        try #require(await fixture.driver.stops == 1)
        try trial.finish(.passed)
    }

    @Test func exitAndConcurrentStopShareConfirmationAndKeepExitTime() async throws {
        let fixture = RuntimeFixture()
        let (owner, events) = try await fixture.start()
        await fixture.driver.pauseStop()
        try #require(owner.observation.current.live?.generation == owner.generation)
        let ended = fixture.clock.now
        await fixture.driver.exit(23)
        await fixture.driver.waitUntilStopping()
        fixture.clock.advance(by: .seconds(8))

        #expect(await fixture.runtime.state == .blocked)
        guard case .retiring(let exit) = owner.observation.current else {
            throw Problem("Exit missing before stop confirmation")
        }
        #expect(exit.generation == owner.id && exit.code == 23)
        await #expect(throws: Problem.self) { _ = try await owner.execute(["true"], mode: .detached) }
        let stop = Task { try await owner.retire() }
        await fixture.driver.resumeStop()

        var iterator = events.makeAsyncIterator()
        guard case .exited(let receipt) = await iterator.next() else { throw Problem("Missing confirmation") }
        #expect(receipt.exit?.code == 23)
        #expect(receipt.exit?.endedAt == ended)
        #expect(try await stop.value.generation == receipt.generation)
        guard case .absent(let confirmed) = owner.observation.current else {
            throw Problem("Stop missing after confirmation")
        }
        #expect(confirmed.generation == receipt.generation && confirmed.exit?.code == 23)
        #expect(await fixture.driver.stops == 1)
    }

    @Test func equalAttemptIDsDoNotTransferAuthorityBetweenContainers() async throws {
        let first = RuntimeFixture()
        let second = RuntimeFixture()
        let binding = first.binding
        let (old, _) = try await first.start()
        let proof = try await old.retire()
        var lifecycle = ControllerLifecycle(.available(second.record))
        let permission = try lifecycle.reserve(binding.id)
        let issued = try lifecycle.dispatch(permission, binding: binding)
        let (active, _) = try await second.runtime.start(issued, binding: binding)

        do {
            try lifecycle.accept(old)
            Issue.record("Accepted a foreign VM")
        } catch is Problem {}
        try lifecycle.accept(active)
        do {
            try lifecycle.retire(proof)
            Issue.record("Accepted a foreign receipt")
        } catch is Problem {}
        #expect(lifecycle.state == .running)
        try lifecycle.retire(await active.retire())
    }
}


func observedExecution(_ binding: NetworkBinding) async throws -> ExecutionObservation {
    let (session, _) = try await RuntimeFixture().start(binding: binding)
    let snapshot = session.observation.current
    _ = try await session.retire()
    return snapshot
}


private struct RuntimeFixture {
    let record: Record
    let clock = ManualClock()
    let driver = RuntimeDriver()
    let runtime: ContainerRuntime
    let binding = offlineBinding()
    var generation: VMGeneration { VMGeneration(container: record.id, attempt: binding.id) }

    init() {
        let spec = Spec(image: "app", command: ["run"])
        record = Record(
            id: ContainerID(),
            service: "app",
            boot: BootConfig(spec: spec, digest: "test", arguments: spec.command),
            manuallyStopped: false,
            pendingCreation: nil
        )
        runtime = ContainerRuntime(container: record.id, factory: driver, clock: clock)
    }

    func launch(
        on target: ContainerRuntime? = nil,
        binding requested: NetworkBinding? = nil
    ) async throws -> RuntimeLaunch {
        let connection = requested ?? binding
        var controller = ControllerLifecycle(.available(record))
        let permission = try controller.reserve(connection.id)
        return try await (target ?? runtime).launch(
            controller.dispatch(permission, binding: connection),
            directory: LaunchDirectory { FileManager.default.temporaryDirectory },
            binding: connection,
            publication: LaunchPublication(BatchPublication(transaction: TransactionID()))
        )
    }

    func start(binding: NetworkBinding? = nil) async throws -> (RuntimeSession, AsyncStream<RuntimeEvent>) {
        guard case .running(let owner, let stream) = try await launch(binding: binding) else {
            throw Problem("Unexpected startup failure")
        }
        return (owner, stream)
    }

    func checkExclusion(_ session: RuntimeSession?, in state: RuntimeLifecycle) async throws {
        if state != .empty {
            await #expect(throws: Problem.self) { _ = try await launch(binding: offlineBinding()) }
            try #require(await driver.launches == 1)
        }
        if state != .running, let session {
            await #expect(throws: Problem.self) { _ = try await session.execute(["true"], mode: .detached) }
        }
    }
}


private actor RuntimeDriver: GuestFactory, Guest {
    private var probe: EffectProbe<Effect>?
    private var reject = false
    private var cancel = false
    private var pause = false
    private var deferredExit = false
    func deferExitUntilAfterStop() { deferredExit = true }
    private let stopping = AsyncStream<Void>.makeStream()
    private let resume = AsyncStream<Void>.makeStream()
    private let codes = AsyncStream<Int32>.makeStream()

    private(set) var live = false
    private(set) var launches = 0
    private(set) var stops = 0
    var reached: Bool { probe?.reached == true }
    var applied: Bool { probe?.applied == true }

    func inject(_ effect: Effect, _ outcome: Delivery) { probe = EffectProbe(effect, delivery: outcome) }
    func cancelAfterCreation() { cancel = true }
    func rejectNextStop() { reject = true }
    func pauseStop() { pause = true }
    func waitUntilStopping() async { for await _ in stopping.stream {} }
    func resumeStop() { resume.continuation.finish() }

    func launch(_ request: consuming GuestLaunch) async -> GuestStartResult {
        launches += 1
        do {
            if probe != nil { try probe?.perform(.launch) { live = true } } else { live = true }
        } catch {
            guard live else { return .absent(error) }
            reject = true
            return .retained(
                IncompleteLaunch(guest: self, cause: error, cleanup: Problem("Interrupted cleanup"))
            )
        }
        if cancel {
            reject = true
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return .running(self)
    }

    func execute(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) throws -> Int32 {
        try permit.begin()
        guard live else { throw Problem("Missing guest") }
        return 0
    }

    func stop() async throws {
        try Task.checkCancellation()
        stops += 1
        if reject {
            reject = false
            throw Problem("Cannot confirm shutdown")
        }
        if pause {
            stopping.continuation.finish()
            for await _ in resume.stream {}
        }
        if probe != nil { try probe?.perform(.stop) { live = false } } else { live = false }
        if !deferredExit { codes.continuation.finish() }
    }

    func exit(_ code: Int32) { codes.continuation.yield(code) }

    func wait() async throws -> Int32 {
        for await code in codes.stream { return code }
        return 0
    }
}
