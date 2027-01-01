import AppleRuntime
import BuildKit
import CaseKinds
import Domain
import Foundation
import NetworkAPI
import Orchestrator

protocol BuilderGuest: Sendable {
    var generation: UUID { get }
    var socket: URL { get }
    var isStopped: Bool { get async }

    func startAndCheckWorker() async throws
    func wait() async throws -> Int32
    func stop(saveCache: Bool) async throws
}


actor BuilderVM: BuilderEndpoint {
    @CaseKind
    enum Machine {
        case stopped
        case running(any BuilderGuest)
        case stopping(any BuilderGuest, Task<Void, Error>)
        case stopFailed(any BuilderGuest)
    }

    private let networks: any NetworkService
    private let makeGuest: @Sendable () async throws -> any BuilderGuest
    private var machine = Machine.stopped
    var phase: Machine.Kind { machine.kind }

    private enum Activity {
        case build(Task<Void, Error>)
        case cleanup(BuilderNetwork, Task<Void, Error>)

        var task: Task<Void, Error> {
            switch self {
            case .build(let task), .cleanup(_, let task): task
            }
        }
    }

    private var active: Activity?
    private var closing = false
    private var networkSuspended = false

    init(networks: any NetworkService, makeGuest: @escaping @Sendable () async throws -> any BuilderGuest) {
        self.networks = networks
        self.makeGuest = makeGuest
    }


    func withConnection(_ body: @escaping @Sendable (URL) async throws -> Void) async throws {
        guard !closing else { throw Problem("Builder is shutting down") }
        guard !networkSuspended else { throw Problem("Builder network recovery pending") }
        guard active == nil else { throw Problem("Builder is busy") }

        let work = Task {
            let socket = try await readySocket()
            try Task.checkCancellation()
            try await body(socket)
            try Task.checkCancellation()
        }

        active = .build(work)
        defer { active = nil }

        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    var networkUse: BuilderUse {
        get async {
            if case .cleanup(let job, _) = active { return .retiring(job) }
            if active != nil { return .running }
            switch machine {
            case .stopped: return .idle
            case .running: return .running
            case .stopping(let vm, _), .stopFailed(let vm):
                let absent = await vm.isStopped
                guard active == nil else { return .running }
                switch machine {
                case .stopped: return .idle
                case .running: return .running
                case .stopping(let current, _), .stopFailed(let current):
                    guard current.generation == vm.generation else { return .running }
                    return absent ? .idle : .awaitingStop(BuilderID(vm.generation))
                }
            }
        }
    }


    /// Use the same exclusive slot as a build, including the final peer
    /// observation. Never shut down a running worker to satisfy a scan.
    func retireNetwork(_ work: BuilderNetwork) async throws {
        // Closing rejects new builds. The stopped owner's network may
        // still require cleanup after the worker has been shut down.
        guard !networkSuspended, active == nil else { return }
        if case .running = machine { return }

        let review = Task {
            do { try await finishRetirement() } catch {
                guard case .stopped = machine else { throw error }
            }
            try Task.checkCancellation()
            try await networks.retireBuilder(work)
        }
        active = .cleanup(work, review)
        defer { active = nil }
        try await review.value
    }

    /// Close admission before the first suspension. An idle worker can be
    /// recreated on demand, but a running build keeps its current network.
    func suspendNetwork() async throws {
        guard active == nil else { throw Problem("Builder network still active") }
        networkSuspended = true
        if case .running(let vm) = machine { retire(vm, saveCache: true) }

        do {
            try await finishRetirement()
        } catch {
            guard case .stopped = machine else { throw error }
            // The old transport may already be gone. Reconcile any remaining
            // registration under the new session after confirming VM absence.
            FileHandle.standardError.write(Data("Builder cleanup pending: \(error)\n".utf8))
        }
    }

    func resumeNetwork() {
        networkSuspended = false
    }


    func cancel() {
        closing = true
        active?.task.cancel()
    }

    func shutdown() async throws {
        cancel()
        _ = await active?.task.result

        if case .running(let vm) = machine { retire(vm, saveCache: true) }
        try await finishRetirement()
    }


    private func readySocket() async throws -> URL {
        try await finishRetirement()
        try Task.checkCancellation()
        if case .running(let vm) = machine { return vm.socket }

        // The previous worker may have disappeared between releasing its
        // lease and unregistering. This slot excludes a concurrent successor.
        if let previous = try await BuilderNetwork(networks.readOnlySnapshot()) {
            try await networks.retireBuilder(previous)
            try Task.checkCancellation()
        }
        let vm = try await makeGuest()
        try await start(vm)

        machine = .running(vm)
        monitor(vm)
        return vm.socket
    }

    private func start(_ vm: any BuilderGuest) async throws {
        do {
            try Task.checkCancellation()
            try await vm.startAndCheckWorker()
            try Task.checkCancellation()
        } catch {
            let startupError = error
            retire(vm)
            do {
                try await finishRetirement()
            } catch {
                throw Problem("\(startupError)\nBuilder cleanup failed: \(error)")
            }
            throw startupError
        }
    }


    private func monitor(_ vm: any BuilderGuest) {
        Task {
            _ = try? await vm.wait()
            guard case .running(let current) = machine, current.generation == vm.generation else { return }

            active?.task.cancel()
            retire(vm)
        }
    }

    private func retire(_ vm: any BuilderGuest, saveCache: Bool = false) {
        machine = .stopping(vm, Task { try await vm.stop(saveCache: saveCache) })
    }

    private func finishRetirement() async throws {
        if case .stopFailed(let vm) = machine {
            guard await vm.isStopped else {
                throw Problem(
                    "Builder VM shutdown is unconfirmed. Restart netcomposed before building again."
                )
            }
            machine = .stopped
        }
        guard case .stopping(let vm, let cleanup) = machine else { return }

        do {
            try await cleanup.value
            guard await vm.isStopped else { throw Problem("Builder VM shutdown is unconfirmed") }
            machine = .stopped
        } catch {
            machine = await vm.isStopped ? .stopped : .stopFailed(vm)
            throw error
        }
    }
}


extension BuilderMachine: BuilderGuest {
    func startAndCheckWorker() async throws {
        do {
            try await start()
            try await BuildKitBuilder.waitUntilReady(socket)
            _ = finishStartup()
        } catch {
            try Task.checkCancellation()
            throw Problem("\(error)\n\(finishStartup())")
        }
    }
}
