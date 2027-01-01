import Foundation
import Synchronization

/// Owners choose deadlines and retry policies. The scope fences admission
/// and keeps even a cancelled or replaced task until it actually finishes.
final class TaskScope: Sendable {
    private struct Registry {
        var closed = false
        var running = [UUID: Task<Void, Never>]()
    }

    private let registry = Mutex(Registry())

    @discardableResult
    func track(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        registry.withLock { state in
            guard !state.closed else { return nil }
            let id = UUID()
            let task = Task { [weak self] in
                defer { self?.finish(id) }
                if !Task.isCancelled { await operation() }
            }
            state.running[id] = task
            return task
        }
    }

    private func finish(_ id: UUID) {
        registry.withLock { $0.running[id] = nil }
    }

    func close() {
        let tasks = registry.withLock { state in
            state.closed = true
            return Array(state.running.values)
        }
        for task in tasks { task.cancel() }
    }

    func drain() async {
        close()
        let tasks = registry.withLock { Array($0.running.values) }
        for task in tasks { await task.value }
    }
}
