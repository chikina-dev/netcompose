import Domain
import Foundation
import Networking

/// One controller owns one writable disk. Lifecycle changes are FIFO even across
/// suspension points. Exec and status never hold the mutation slot.
public actor Controller {
    public private(set) var state: State
    public private(set) var lastExit: Int32?
    public private(set) var failure: String?

    private let files: ContainerFiles
    private let runtime: any Runtime
    private let retryDelay: @Sendable (Duration) async throws -> Void

    private var record: Record?
    private var lease: Lease?
    private var identity = UUID()
    private var removing = false

    private var guest: (any Guest)?
    private var generation = UUID()

    private var retry: Task<Void, Never>?
    private var retries = 0

    private var busy = false
    private var queue = [CheckedContinuation<Void, Never>]()
    private var closing = false


    public init(
        files: ContainerFiles,
        runtime: any Runtime,
        retryDelay: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) throws {
        self.files = files
        self.runtime = runtime
        self.retryDelay = retryDelay

        let storage = try files.inspect()
        self.record = storage.record

        switch storage {
        case .absent: state = .absent
        case .stored: state = .stopped
        case .deleting:
            state = .failed
            removing = true
            failure = "Interrupted deletion. Retry down."
        }
    }


    public nonisolated var owner: Owner { Owner(project: files.project, service: files.service) }
    public var savedBoot: BootConfig? { record?.boot }
    public var restoreSpec: Spec? { removing ? nil : record?.boot.spec }

    public var status: ContainerStatus {
        ContainerStatus(identity: identity, service: owner.service, state: state, lastExit: lastExit)
    }

    public var interfaceSnapshot: (UUID, [Link])? {
        guard state == .running, let lease else { return nil }

        return (generation, lease.links)
    }

    func observe() throws -> Observation {
        guard !closing else { throw Problem("Daemon shutting down") }

        return Observation(
            owner: owner,
            state: state,
            saved: record?.boot,
            hasLease: lease != nil,
            removing: removing
        )
    }


    public func execute(_ arguments: [String], mode: Execution) async throws -> Int32 {
        guard !closing,
            !arguments.isEmpty,
            Lifecycle.plan(state, .exec) == .perform([.exec]),
            let guest
        else {
            throw Problem("exec requires a running container and command")
        }

        return try await guest.execute(arguments, mode: mode)
    }

    public func openLogs() throws -> (ContainerStatus, FileHandle, FileHandle) {
        guard record != nil, !removing else { throw Problem("No logs for \(owner.service)") }

        let (out, err) = try files.openLogs()
        return (status, out, err)
    }


    public func restore(reserved: Lease? = nil) async throws {
        guard !removing else { return }

        if let reserved {
            guard reserved.owner == owner, lease == nil else { throw Problem("Unexpected network owner") }
            lease = reserved
        }

        guard let record,
            record.boot.spec.restart.restoreAfterDaemonRestart(manualStop: record.manuallyStopped)
        else { return }

        try await apply(.start)
    }

    public func shutdown() async throws {
        closing = true

        await enter()
        defer { leave() }

        invalidate()
        if let guest {
            try await guest.stop()
            self.guest = nil
            state = .stopped
        }

        await releaseNetworks()
    }


    public func apply(_ action: Action, spec: Spec? = nil) async throws {
        await enter()
        defer { leave() }

        let snapshot = try observe()
        var resolved: BootConfig?
        if action == .up, let spec {
            resolved = try await runtime.resolve(spec)
        }

        let change = try Change(action, current: snapshot, resolved: resolved)

        var reservation: Lease?
        if let requests = change.reservation {
            reservation = try await runtime.networks.reserve([owner: requests])[owner]
        }

        if change.stopBeforeStart {
            try await stopForRestart()
        }

        _ = try await execute(change, taking: reservation)
    }

    /// Restart stops run in reverse dependency order, but the persisted
    /// intent remains "running" throughout the restart.
    func stopForRestart() async throws {
        invalidate()

        do {
            try await stopGuest()
        } catch {
            fail(error)
            throw error
        }
    }


    func execute(_ change: Change, taking reservation: Lease?) async throws -> ContainerStatus {
        if let reservation { lease = reservation }

        do {
            if change.reconcile {
                try await reconcile()
            }
            try persistIntent(change.action)

            if change.steps.isEmpty {
                if change.action == .stop || change.action == .down { invalidate() }
                return status
            }

            invalidate()
            retries = 0
            failure = nil

            for step in change.steps {
                switch step {
                case .prepare:
                    guard let boot = change.boot else { throw Problem("Missing resolved configuration") }

                    try transition(.preparing)
                    record = try await files.prepare(boot, runtime: runtime)
                    try transition(.prepared)

                case .start:
                    try await launch()

                case .stop:
                    try await stopGuest()

                case .remove:
                    try await removeStorage()

                case .exec:
                    throw Problem("Unexpected exec step")
                }
            }

            return status
        } catch {
            if reservation != nil && guest == nil {
                await releaseNetworks()
            }

            fail(error)
            throw error
        }
    }

    func rollbackCreation() async throws {
        let cleanup = try Change(.down, current: observe())
        _ = try await execute(cleanup, taking: nil)
    }


    private func reconcile() async throws {
        if let guest {
            try await guest.stop()
            self.guest = nil
        }

        let stored = try files.inspect()
        guard stored.record == record else { throw Problem("Container ownership changed: \(owner.service)") }
        if case .deleting = stored { removing = true }

        state = record == nil ? .absent : .stopped
        failure = nil
    }

    private func persistIntent(_ action: Action) throws {
        guard let record, !removing else { return }
        self.record = try files.setManualStop(action == .stop || action == .down, for: record)
    }

    private func removeStorage() async throws {
        guard guest == nil, let record else { throw Problem("Cannot remove attached storage") }

        try transition(.removing)
        removing = true

        try files.remove(record)
        await releaseNetworks()

        identity = UUID()
        self.record = nil
        removing = false
        lastExit = nil

        try transition(.removed)
    }

    private func releaseNetworks() async {
        if let lease {
            await runtime.networks.release(lease)
            self.lease = nil
        }
    }


    private func launch() async throws {
        guard let record, try files.load() == record, guest == nil else {
            throw Problem("Inconsistent storage or VM")
        }

        try transition(.starting)
        guard let lease else { throw Problem("No network allocation") }

        let links = try await runtime.networks.bind(lease)
        let vm = try await runtime.launch(record.boot, directory: files.directory, links: links)
        guest = vm

        let token = UUID()
        generation = token
        lastExit = nil
        try transition(.started)

        Task { [weak self] in
            do {
                let code = try await vm.wait()
                await self?.finished(token, result: .success(code))
            } catch {
                await self?.finished(token, result: .failure(error))
            }
        }
    }

    private func stopGuest() async throws {
        guard let guest else { throw Problem("Missing VM") }

        try transition(.stopping)
        try await guest.stop()
        self.guest = nil

        try transition(.stopped)
    }


    private func finished(_ token: UUID, result: Result<Int32, Error>) async {
        await enter()
        defer { leave() }

        guard !closing, generation == token, let guest, let record else { return }

        do {
            try await guest.stop()
            self.guest = nil

            let code = try result.get()
            lastExit = code
            try transition(.exited)

            guard record.boot.spec.restart.shouldRetry(exit: code, retries: retries) else { return }
            let delay = min(30_000, 100 << min(retries, 9))
            retries += 1

            retry = Task { [weak self, retryDelay] in
                do {
                    try await retryDelay(.milliseconds(delay))
                } catch {
                    return
                }

                await self?.retryIfCurrent(token)
            }
        } catch {
            fail(error)
        }
    }

    private func retryIfCurrent(_ token: UUID) async {
        await enter()
        defer { leave() }

        guard !closing, generation == token, state == .exited, record?.manuallyStopped == false else {
            return
        }

        do {
            try await launch()
        } catch {
            fail(error)
        }
    }

    private func invalidate() {
        retry?.cancel()
        retry = nil
        generation = UUID()
    }


    private func transition(_ event: Event) throws {
        guard let next = Lifecycle.reduce(state, event) else {
            throw Problem("Invalid transition: \(state) + \(event)")
        }

        state = next
    }

    private func fail(_ error: Error) {
        state = .failed
        failure = String(describing: error)
    }


    func enter() async {
        if busy {
            await withCheckedContinuation { queue.append($0) }
        } else {
            busy = true
        }
    }

    func leave() {
        if queue.isEmpty {
            busy = false
        } else {
            queue.removeFirst().resume()
        }
    }
}
