import Domain
import Foundation

/// A retry cancellation can race the exit write without changing its owner.
/// An exit can be merged only with the history it followed, or the same
/// history with its retry cancelled by a persisted stop.
package struct ExitUpdate: Codable, Equatable, Sendable {
    package let container: ContainerID
    package let exit: RestartHistory.Exit
    private let prior: RestartHistory
    package let suppressRetry: Bool
    private let window: RestartHistory.RetryWindow?

    init(
        container: ContainerID,
        exit: GuestExit,
        prior: RestartHistory,
        suppressRetry: Bool,
        window: RestartHistory.RetryWindow? = nil
    ) {
        self.container = container
        self.exit = RestartHistory.Exit(generation: exit.generation, code: exit.code, time: exit.observedAt)
        self.prior = prior
        self.suppressRetry = suppressRetry
        self.window = window
    }

    package func merging(with current: RestartHistory, manual: Bool) throws -> RestartHistory {
        var next = prior
        try next.exited(exit.generation, code: exit.code, at: exit.time)
        next.window = window
        let recorded = next
        if manual || suppressRetry { next.cancel() }

        var stopped = prior
        stopped.cancel()
        // Shutdown can overtake the acknowledgement of the original exit.
        // Only that exact saved exit, including its retry window, can be cancelled.
        guard current == prior || current == recorded || current == next || (manual && current == stopped)
        else {
            throw Problem("Exit history changed")
        }
        return next
    }
}


/// Keep the cause of the current retry distinct from the outcome of its VM.
/// A stop can record a second exit without losing the first observation.
package struct RestartHistory: Codable, Equatable, Sendable {
    package struct RetryWindow: Codable, Equatable, Sendable {
        package let earliest: Date
        package let remaining: Int
    }

    package struct Exit: Codable, Equatable, Sendable {
        package let generation: UUID
        package let code: Int32?
        package let time: Date
    }

    package private(set) var attempts = 0
    package private(set) var lastExit: Exit?
    package private(set) var consumedExit: Exit?
    package private(set) var dispatched: UUID?
    package fileprivate(set) var window: RetryWindow?
    private var cancelled = false

    package init() {}

    var phase: RestartLifecycle {
        if cancelled { return .cancelled }
        if dispatched != nil { return .dispatched }
        return lastExit == nil ? .fresh : .exited
    }

    package var unconsumed: Exit? {
        guard !cancelled, dispatched == nil else { return nil }
        return lastExit
    }

    func eligibleExit(for policy: RestartPolicy) -> Exit? {
        guard let exit = unconsumed, attempts < Int.max,
            policy.shouldRetry(exit: exit.code, retries: attempts)
        else { return nil }
        return exit
    }

    /// Preparing a retry can delay the same exit without consuming its budget.
    /// A later deadline may be the only difference after a lost commit reply.
    /// A different exit, attempt count, cancellation or consumption changes the owner.
    func confirmsRetry(from previous: Self) -> Bool {
        guard let exit = previous.unconsumed else { return false }
        if self == previous { return true }
        guard let earliest = window?.earliest else { return false }
        var expected = previous
        do { try expected.postponeRetry(for: exit.generation, until: earliest) } catch { return false }
        return self == expected
    }

    mutating func postponeRetry(for generation: UUID, until deadline: Date) throws {
        guard unconsumed?.generation == generation else { throw Problem("Expired retry preparation") }
        window = RetryWindow(
            earliest: max(window?.earliest ?? .distantPast, deadline),
            remaining: window?.remaining ?? (Int.max - attempts)
        )
    }

    package mutating func exited(_ generation: UUID, code: Int32?, at time: Date) throws {
        let matches = dispatched == nil || dispatched == generation
        guard phase.decide(matches ? .exit : .stale) == .perform(.recordExit),
            lastExit?.generation != generation
        else { throw Problem("Unexpected guest exit") }

        lastExit = Exit(generation: generation, code: code, time: time)
        window = nil
        dispatched = nil
    }

    package mutating func dispatch(_ attempt: UUID, after generation: UUID) throws {
        let matches = lastExit?.generation == generation && attempt != generation
        guard phase.decide(matches ? .dispatch : .stale) == .perform(.consumeExit), attempts < Int.max else {
            throw Problem("Expired automatic restart")
        }

        consumedExit = lastExit
        attempts += 1
        dispatched = attempt
    }

    mutating func replaceDispatch(_ previous: UUID, with replacement: UUID) throws {
        let matches = dispatched == previous && previous != replacement && lastExit?.generation != replacement
        guard phase.decide(matches ? .replace : .stale) == .perform(.replaceAttempt) else {
            throw Problem("Restart attempt changed")
        }
        dispatched = replacement
    }

    package func resuming(attempt: UUID) -> Self {
        var updated = self
        updated.dispatched = attempt
        updated.cancelled = false
        return updated
    }

    package mutating func cancel() {
        if phase.decide(.cancel) == .perform(.invalidate) { cancelled = true }
    }
}


struct RestartBackoff: Sendable {
    private var launchedAt: ContinuousClock.Instant?
    private var shortExits = 0

    mutating func started(at instant: ContinuousClock.Instant) {
        launchedAt = instant
    }

    mutating func delay(after instant: ContinuousClock.Instant) -> Duration {
        if let launchedAt, instant - launchedAt >= .seconds(10) {
            shortExits = 0
        }
        launchedAt = nil

        let milliseconds = min(30_000, 100 << shortExits)
        shortExits = min(shortExits + 1, 9)
        return .milliseconds(milliseconds)
    }
}
