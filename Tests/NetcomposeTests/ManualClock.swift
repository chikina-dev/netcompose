import Domain
import Foundation
import Lifecycle
import Orchestrator
import Synchronization

final class ManualClock: LifecycleClock {
    typealias Instant = ContinuousClock.Instant

    private struct Alarm {
        let deadline: Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        let start = Instant.now
        let wallStart: Date
        var elapsed = Duration.zero
        var now: Instant { start + elapsed }
        var alarms = [UUID: Alarm]()
        var observers = [UUID: AsyncStream<Void>.Continuation]()

        func signalChange() {
            for observer in observers.values { observer.yield() }
        }
    }

    private let state: Mutex<State>

    private let deliverAlarms: Bool

    init(wallNow: Date = Date(), deliverAlarms: Bool = true) {
        self.deliverAlarms = deliverAlarms
        state = Mutex(State(wallStart: wallNow))
    }

    var now: Instant { state.withLock { $0.now } }
    var wallNow: Date { wallDeadline(after: .zero) }

    // Splitting an advance across wakeups must not change a stored wall deadline.
    func wallDeadline(after delay: Duration) -> Date {
        state.withLock { state in
            let (seconds, attoseconds) = (state.elapsed + delay).components
            return state.wallStart.addingTimeInterval(Double(seconds) + Double(attoseconds) / 1e18)
        }
    }
    var minimumResolution: Duration { .nanoseconds(1) }
    var pending: Int { state.withLock { $0.alarms.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let waiting = state.withLock { state in
                    guard !Task.isCancelled, !deliverAlarms || deadline > state.now else { return false }
                    state.alarms[id] = Alarm(deadline: deadline, continuation: continuation)
                    state.signalChange()
                    return true
                }
                if !waiting { continuation.resume() }
            }
            try Task.checkCancellation()
        } onCancel: {
            let alarm = self.state.withLock { $0.alarms.removeValue(forKey: id) }
            alarm?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        precondition(duration >= .zero)
        let ready = state.withLock { state in
            state.elapsed += duration
            let due = state.alarms.filter { deliverAlarms && $0.value.deadline <= state.now }
            for id in due.keys { state.alarms[id] = nil }
            state.signalChange()
            return due.values
        }
        for alarm in ready { alarm.continuation.resume() }
    }

    func waitForAlarm(in duration: Duration) async throws {
        _ = try await waitForDeadline(now + duration, includingEarlier: false)
    }

    /// The scheduler sleeps once for its earliest key. Drive unrelated
    /// earlier deliveries before requiring the exact alarm under test.
    func advanceBeforeAlarm(at deadline: Instant) async throws {
        while true {
            let next = try await waitForDeadline(deadline, includingEarlier: true)
            if next == deadline {
                advance(by: max(.zero, deadline - now - .nanoseconds(1)))
                return
            }
            guard next > now else { throw Problem("Alarm did not advance") }
            advance(by: next - now)
        }
    }

    private func waitForDeadline(_ deadline: Instant, includingEarlier: Bool) async throws -> Instant {
        let id = UUID()
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { $0.observers[id] = changes.continuation }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            changes.continuation.finish()
        }
        defer {
            timeout.cancel()
            state.withLock { $0.observers[id] = nil }
            changes.continuation.finish()
        }

        // Subscribe before reading so that a concurrent registration is not lost.
        changes.continuation.yield()
        for await _ in changes.stream {
            try Task.checkCancellation()
            let next = state.withLock { state in
                state.alarms.values.map(\.deadline).filter {
                    includingEarlier ? $0 <= deadline : $0 == deadline
                }.min()
            }
            if let next { return next }
        }
        try Task.checkCancellation()
        throw Problem("Missing alarm in \(deadline - now)")
    }
}
