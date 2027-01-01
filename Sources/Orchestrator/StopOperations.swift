import Lifecycle
import Session

/// A reply is consumed once. Its operation remains owned until execution
/// finishes or admission closes and the controller takes over on shutdown.
struct StopOperations {
    private struct Entry {
        let operation: OperationScope
        let task: Task<Void, Never>
        var reply: CheckedContinuation<Output, Never>?
        var timer: Task<Void, Never>?
    }

    private var entries = [OperationID: Entry]()

    var tasks: [Task<Void, Never>] { entries.values.map(\.task) }

    mutating func register(
        _ operation: OperationScope,
        task: Task<Void, Never>,
        reply: CheckedContinuation<Output, Never>
    ) {
        entries[operation.id] = Entry(operation: operation, task: task, reply: reply)
    }

    func needsDeadline(_ id: OperationID) -> Bool {
        guard let entry = entries[id] else { return false }
        return entry.reply != nil && entry.timer == nil
    }

    mutating func arm(_ id: OperationID, timer: Task<Void, Never>?) {
        entries[id]?.timer = timer
    }

    /// Closing cancels the deadline timer. The accepted request still
    /// belongs to the worker, but its caller need not wait for the VM.
    mutating func closeAcceptedWaiters() {
        for entry in entries.values where entry.operation.registered {
            expire(entry.operation)
        }
    }

    mutating func expire(_ operation: OperationScope) {
        let id = operation.id
        guard let reply = entries[id]?.reply else { return }
        entries[id]?.reply = nil
        switch operation.expireStop() {
        case .accepted:
            reply.resume(
                returning: Output(
                    code: 2,
                    stderr: "Stop accepted. Waiting for confirmation.\n",
                    operationID: id.value
                )
            )
        case .unsaved:
            reply.resume(returning: Output(code: 2, stderr: "Stop registration pending.\n"))
        case .expired:
            reply.resume(returning: Output(code: 1, stderr: "\(StopAdmissionExpired())\n"))
        }
    }

    mutating func finish(_ id: OperationID, result: Output) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.timer?.cancel()
        entry.reply?.resume(returning: result)
    }
}
