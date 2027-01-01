import Domain
import Foundation
import NetworkAPI
import Synchronization

/// Carry the original storage owner across network setup. Every use of
/// its path must identify the same disk and immutable boot configuration.
package struct LaunchDirectory: Sendable {
    let resolve: @Sendable () throws -> URL

    init(_ resolve: @escaping @Sendable () throws -> URL) { self.resolve = resolve }

    package func verified() throws -> URL { try resolve() }
}

/// Only a runtime that claimed the VM slot can pass a launch to the driver.
package struct GuestLaunch: ~Copyable, Sendable {
    package let config: BootConfig
    package let directory: LaunchDirectory
    package let binding: NetworkBinding
    package let publication: LaunchPublication

    fileprivate init(
        _ dispatch: consuming VMDispatch,
        directory: LaunchDirectory,
        binding: NetworkBinding,
        publication: LaunchPublication
    ) throws {
        try dispatch.delivery.begin(binding)
        config = dispatch.boot
        self.directory = directory
        self.binding = binding
        self.publication = publication
    }
}


struct VMGeneration: Hashable, Sendable {
    let container: ContainerID
    let attempt: UUID
}

struct GuestExit: Sendable {
    let generation: UUID
    let code: Int32?
    let error: String?
    let observedAt: Date
    let endedAt: ContinuousClock.Instant
}

struct StoppedVM: Sendable {
    let generation: VMGeneration
    let exit: GuestExit?

    fileprivate init(_ generation: VMGeneration, exit: GuestExit? = nil) {
        self.generation = generation
        self.exit = exit
    }
}

enum RuntimeEvent: Sendable {
    case exited(StoppedVM)
    case blocked(VMGeneration, Error)
}

enum RuntimeLaunch: Sendable {
    case running(RuntimeSession, AsyncStream<RuntimeEvent>)
    case absent(StoppedVM, Error)
    case blocked(RuntimeSession, Error)
}


/// A snapshot identifies the running generation, never a right to use it later.
struct LiveGeneration: Sendable {
    let generation: VMGeneration

    fileprivate init(_ generation: VMGeneration) { self.generation = generation }
}

enum ExecutionObservation: Sendable {
    case running(LiveGeneration)
    case stopping
    case retiring(GuestExit)
    case absent(StoppedVM)
    case unconfirmed

    var live: LiveGeneration? {
        if case .running(let live) = self { return live }
        return nil
    }
}


/// Exit is recorded before cleanup can suspend. The final event remains
/// available to a later reviewer even when notification is lost.
final class VMObservation: Sendable {
    let generation: VMGeneration
    private let execution = Mutex<ExecutionObservation>(.unconfirmed)
    private let completion = Mutex<RuntimeEvent?>(nil)

    private let project: ProjectPublications

    private let scope: LaunchScope

    fileprivate init(_ generation: VMGeneration, project: ProjectPublications, scope: LaunchScope) {
        self.generation = generation
        self.project = project
        self.scope = scope
    }

    deinit {
        scope.retire(generation)
        project.retire(generation)
    }

    static func closeAccess(_ observations: [VMObservation]) {
        for group in Dictionary(grouping: observations, by: { ObjectIdentifier($0.project) }).values {
            group.first?.project.stop(group.map(\.generation))
        }
    }

    var isStopping: Bool { project.isStopping(generation) }

    var current: ExecutionObservation {
        let observed = execution.withLock { $0 }
        switch observed {
        case .running, .unconfirmed:
            return scope.isClosed || isStopping ? .stopping : observed
        case .retiring, .absent, .stopping:
            return observed
        }
    }
    var result: RuntimeEvent? { completion.withLock { $0 } }

    fileprivate func started() {
        execution.withLock { $0 = .running(LiveGeneration(generation)) }
    }

    fileprivate func retiring() {
        execution.withLock { state in
            if case .running = state { state = .unconfirmed }
        }
    }

    fileprivate func record(_ exit: GuestExit) {
        execution.withLock { $0 = .retiring(exit) }
    }

    fileprivate func stopped() -> StoppedVM {
        defer { scope.retire(generation) }
        return execution.withLock { state in
            let exit: GuestExit? = if case .retiring(let event) = state { event } else { nil }
            let receipt = StoppedVM(generation, exit: exit)
            state = .absent(receipt)
            return receipt
        }
    }

    fileprivate func complete(_ event: RuntimeEvent) {
        completion.withLock { $0 = event }
    }
}


/// Preparation can suspend. Only the original VM can admit the actual
/// process start, and closing admission does not cancel an existing process.
public struct ExecPermit: ~Copyable, Sendable {
    private let observation: VMObservation

    fileprivate init(_ observation: VMObservation) {
        self.observation = observation
    }

    public consuming func begin() throws {
        guard observation.current.live != nil else { throw Problem("VM is no longer available") }
    }
}


/// A session names one VM. The guest handle never leaves its runtime.
struct RuntimeSession: Sendable {
    let observation: VMObservation
    var generation: VMGeneration { observation.generation }
    private let runtime: ContainerRuntime

    fileprivate init(
        _ generation: VMGeneration,
        runtime: ContainerRuntime,
        project: ProjectPublications,
        scope: LaunchScope
    ) {
        observation = VMObservation(generation, project: project, scope: scope)
        self.runtime = runtime
    }

    var id: UUID { generation.attempt }

    func execute(_ arguments: [String], mode: Execution) async throws -> Int32 {
        try await runtime.execute(arguments, mode: mode, for: generation)
    }

    func observeForPublication() async throws -> StoppedVM? {
        try await runtime.observeForPublication(generation)
    }

    func retire() async throws -> StoppedVM {
        try await runtime.stop(generation)
    }
}


actor ContainerRuntime {
    nonisolated let container: ContainerID
    private let factory: any GuestFactory
    private let clock: any LifecycleClock

    private let launches: LaunchScope
    private let controller: UUID

    private struct Instance {
        let observation: VMObservation
        let guest: any Guest
        let exitObserved: Task<Void, Never>?
        var generation: VMGeneration { observation.generation }
    }

    private enum Slot {
        case empty(StoppedVM?)
        case launching
        case running(Instance)
        case stopping(VMGeneration, Task<StoppedVM, Error>)
        case blocked(Instance)
    }

    private var slot = Slot.empty(nil)

    init(
        container: ContainerID,
        factory: any GuestFactory,
        clock: any LifecycleClock,
        launches: LaunchScope = LaunchScope(),
        controller: UUID = UUID()
    ) {
        self.controller = controller
        self.launches = launches
        self.container = container
        self.factory = factory
        self.clock = clock
    }

    var state: RuntimeLifecycle {
        switch slot {
        case .empty: .empty
        case .running: .running
        case .launching, .stopping, .blocked: .blocked
        }
    }


    func launch(
        _ permit: consuming VMDispatch,
        directory: LaunchDirectory,
        binding: NetworkBinding,
        publication: LaunchPublication,
        acceptRemoval: LaunchScope.RemovalHandoff? = nil
    ) async throws -> RuntimeLaunch {
        let generation = permit.generation
        guard generation.container == container, generation.attempt == binding.id,
            state.decide(.launch) == .perform(.launch)
        else { throw Problem("Stale or overlapping VM launch") }

        try launches.register(
            generation,
            for: controller,
            service: binding.lease.owner.service,
            dependencies: permit.boot.spec.dependsOn,
            project: publication.batch.project,
            acceptRemoval: acceptRemoval
        )
        let session = RuntimeSession(
            generation,
            runtime: self,
            project: publication.batch.project,
            scope: launches
        )
        slot = .launching
        let request: GuestLaunch
        do {
            try Task.checkCancellation()
            request = try GuestLaunch(
                permit,
                directory: directory,
                binding: binding,
                publication: publication
            )
        } catch {
            let receipt = session.observation.stopped()
            slot = .empty(receipt)
            return .absent(receipt, error)
        }

        let guest: any Guest
        switch await factory.launch(request) {
        case .running(let started):
            guest = started
        case .retained(let partial):
            return await reclaim(partial.guest, session: session, cause: partial.cause)
        case .absent(let error):
            let receipt = session.observation.stopped()
            slot = .empty(receipt)
            return .absent(receipt, error)
        }

        if Task.isCancelled {
            return await reclaim(guest, session: session, cause: CancellationError())
        }
        let observation = session.observation
        observation.started()
        let (events, sink) = AsyncStream<RuntimeEvent>.makeStream()
        let observed = Task { [weak self, clock] in
            let result: Result<Int32, Error>
            do { result = .success(try await guest.wait()) } catch { result = .failure(error) }
            let exit = GuestExit(
                generation: generation.attempt,
                code: try? result.get(),
                error: result.failureDescription,
                observedAt: Date(),
                endedAt: clock.now
            )
            guard let self else {
                sink.finish()
                return
            }
            await self.observe(exit, for: observation, notifying: sink)
        }
        slot = .running(Instance(observation: observation, guest: guest, exitObserved: observed))
        return .running(session, events)
    }

    private func reclaim(_ guest: any Guest, session: RuntimeSession, cause: Error) async -> RuntimeLaunch {
        slot = .blocked(Instance(observation: session.observation, guest: guest, exitObserved: nil))
        do {
            let receipt = try await stop(session.generation)
            return .absent(receipt, cause)
        } catch {
            return .blocked(session, Problem("\(cause). VM cleanup pending: \(error)"))
        }
    }


    /// A natural exit can reach the runtime while the controller still
    /// holds the batch mutation slot. Do not wait for its queued callback.
    fileprivate func observeForPublication(_ generation: VMGeneration) async throws -> StoppedVM? {
        let stopped: StoppedVM
        switch slot {
        case .running(let instance) where instance.generation == generation:
            guard instance.observation.current.live != nil else { throw Problem("Unverified running VM") }
            return nil
        case .stopping(let owner, let task) where owner == generation:
            stopped = try await task.value
        case .empty(let receipt?) where receipt.generation == generation:
            stopped = receipt
        default: throw Problem("Unverified VM generation")
        }
        guard stopped.exit != nil else { throw Problem("VM stopped before publication") }
        return stopped
    }

    fileprivate func execute(
        _ arguments: [String],
        mode: Execution,
        for generation: VMGeneration
    ) async throws -> Int32 {
        guard case .running(let instance) = slot,
            let live = instance.observation.current.live,
            state.decide(live.generation == generation ? .execute : .stale) == .allow
        else { throw Problem("VM is no longer running") }
        return try await instance.guest.execute(
            arguments,
            mode: mode,
            permit: ExecPermit(instance.observation)
        )
    }

    fileprivate func stop(_ generation: VMGeneration) async throws -> StoppedVM {
        switch slot {
        case .empty(let receipt?) where receipt.generation == generation:
            return receipt
        case .stopping(let owner, let task) where owner == generation:
            return try await task.value
        case .running(let instance), .blocked(let instance):
            let input: RuntimeLifecycle.Input = instance.generation == generation ? .stop : .stale
            return try await beginRetirement(instance, input: input).value
        default:
            throw Problem("Stale VM stop")
        }
    }

    private func beginRetirement(
        _ instance: Instance,
        input: RuntimeLifecycle.Input
    ) throws -> Task<StoppedVM, Error> {
        guard state.decide(input) == .perform(.stop) else { throw Problem("Invalid VM retirement") }

        instance.observation.retiring()
        // Install the shared task before suspending. Cancellation of a client
        // cannot cancel cleanup or let another caller issue a second stop.
        let task = Task {
            do {
                try await instance.guest.stop()
            } catch {
                slot = .blocked(instance)
                throw error
            }

            // The observer does not await retirement. It can finish after
            // stop() returned, but never after this generation is released.
            await instance.exitObserved?.value
            let receipt = instance.observation.stopped()
            slot = .empty(receipt)
            return receipt
        }
        slot = .stopping(instance.generation, task)
        return task
    }


    // Recording exit and installing its cleanup task are one actor turn.
    // Publication and explicit stop can join, but cannot steal notification.
    private func observe(
        _ exit: GuestExit,
        for observation: VMObservation,
        notifying sink: AsyncStream<RuntimeEvent>.Continuation
    ) {
        launches.observeExit { observation.record(exit) }
        guard case .running(let instance) = slot, instance.observation === observation else {
            sink.finish()
            return
        }

        let retirement = Result { try beginRetirement(instance, input: .exit) }
        Task {
            let event: RuntimeEvent
            do { event = .exited(try await retirement.get().value) } catch {
                event = .blocked(observation.generation, error)
            }
            observation.complete(event)
            sink.yield(event)
            sink.finish()
        }
    }
}


extension Result where Success == Int32, Failure == Error {
    fileprivate var failureDescription: String? {
        if case .failure(let error) = self { return String(describing: error) }
        return nil
    }
}
