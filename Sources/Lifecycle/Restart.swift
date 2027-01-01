import CaseKinds
import Domain
import Foundation

/// A policy owner may postpone or cancel an existing reason. Only a
/// launch reservation can consume it or assign a new VM generation.
package struct RestartEdit: Sendable {
    enum Change: Sendable {
        case postpone(UUID, Date)
        case cancel
    }

    package let target: ContainerID
    package let prior: RestartHistory
    let change: Change

    package func applying(to current: RestartHistory) throws -> RestartHistory {
        guard current == prior else { throw Problem("Restart owner changed") }
        var next = current
        switch change {
        case .postpone(let exit, let deadline):
            try next.postponeRetry(for: exit, until: deadline)
        case .cancel:
            next.cancel()
        }
        return next
    }
}

/// A timer identifies one reservation, including when the same exit is rearmed.
package struct RestartTicket: Equatable, Sendable {
    package let container: ContainerID
    let exit: UUID
    let deadline: ContinuousClock.Instant
    private let reservation = UUID()

    init(container: ContainerID, exit: UUID, deadline: ContinuousClock.Instant) {
        self.container = container
        self.exit = exit
        self.deadline = deadline
    }
}

@Permit
struct RestartPermit: ~Copyable, Sendable {
    fileprivate let ticket: RestartTicket
}

extension RestartPermit {
    var reason: LaunchReason { .retry(ticket) }
}


@CaseKind
enum RetrySchedule {
    case idle
    case waiting(RestartTicket)
    case deferred(RestartTicket, retryAt: ContinuousClock.Instant? = nil)
    case preparing(RestartTicket)

    var deadline: ContinuousClock.Instant? {
        if case .waiting(let ticket) = self { return ticket.deadline }
        return nil
    }

    /// Only a publication wait is discharged by the transaction's receipt.
    /// A preparation backoff is owned by its clock, even on the same ticket.
    var awaitingCommit: RestartTicket? {
        guard case .deferred(let ticket, nil) = self else { return nil }
        return ticket
    }

    var deferred: RestartTicket? {
        if case .deferred(let ticket, _) = self { return ticket }
        return nil
    }

    func due(_ ticket: RestartTicket, at now: ContinuousClock.Instant) -> Bool {
        guard case .waiting(let current) = self else { return false }
        return current == ticket && ticket.deadline <= now
    }

    mutating func cancel() { self = .idle }
}


/// Owned by the controller's mutation slot. The scheduler only delivers
/// notifications. All restart decisions and history writes are synchronous.
struct Restart {
    private let store: any RestartStore
    private var owner: ContainerID?
    private var policy = RestartPolicy.no
    private(set) var history = RestartHistory()
    private(set) var schedule = RetrySchedule.idle
    private(set) var backoff = RestartBackoff()
    private var preparationBackoff = RestartBackoff()
    private var saving: ExitObligation?

    private struct ExitObligation {
        let observed: GuestExit
        var suppressRetry = false
        var window: RestartHistory.RetryWindow?
        var backoff = RestartBackoff()
        var retryAt: ContinuousClock.Instant?
    }

    var pendingExit: GuestExit? { saving?.observed }

    enum Outlook: Equatable {
        case savingExit, waiting, preparing, confirming, finished
    }

    func outlook(awaitingDecision: Bool) -> Outlook {
        if awaitingDecision { return .confirming }
        if saving != nil { return .savingExit }
        switch schedule {
        case .idle: return .finished
        case .waiting, .deferred: return .waiting
        case .preparing: return .preparing
        }
    }

    var isScheduled: Bool { schedule.kind != .idle }

    mutating func nextPreparationDelay(at now: ContinuousClock.Instant) -> Duration {
        preparationBackoff.delay(after: now)
    }

    mutating func schedulePreparation(_ ticket: RestartTicket, using clock: any LifecycleClock) throws {
        guard case .deferred(ticket, nil) = schedule else { return }
        let now = clock.now
        let delay = nextPreparationDelay(at: now)
        // Keep the local wakeup even when the store is temporarily unavailable.
        schedule = .deferred(ticket, retryAt: now + delay)
        let deadline = clock.wallDeadline(after: delay)
        try update(.postpone(ticket.exit, deadline))
    }

    /// A successful postponement may lose both its reply and the immediate
    /// readback. Reconcile that same exit before issuing a fresh ticket.
    mutating func resumePreparation(_ ticket: RestartTicket, using clock: any LifecycleClock) throws {
        let now = clock.now
        guard case .deferred(ticket, let deadline?) = schedule, deadline <= now,
            owner == ticket.container, eligibleExit?.generation == ticket.exit
        else { return }

        let saved: RestartHistory
        do {
            saved = try store.restartHistory(ticket.container)
        } catch {
            let delay = nextPreparationDelay(at: now)
            schedule = .deferred(ticket, retryAt: now + delay)
            throw error
        }

        guard saved.confirmsRetry(from: history) else {
            schedule.cancel()
            return
        }
        history = saved
        let remaining = saved.window?.earliest.timeIntervalSince(clock.wallNow) ?? 0
        arm(at: clock.now + .seconds(max(0, remaining)))
    }

    init(store: any RestartStore) {
        self.store = store
    }

    mutating func bind(_ record: Record, history: RestartHistory) {
        schedule.cancel()
        owner = record.id
        preparationBackoff = RestartBackoff()
        policy = record.boot.spec.restart
        self.history = history
        backoff = RestartBackoff()
    }

    mutating func clear() {
        cancelExitTimer()
        schedule.cancel()
        self = Restart(store: store)
    }

    var eligibleExit: RestartHistory.Exit? { history.eligibleExit(for: policy) }

    func snapshot(code: Int32?) -> ExitSnapshot {
        let deadline = wakeup?.deadline ?? schedule.awaitingCommit?.deadline
        return ExitSnapshot(code: code, retries: history.attempts, retryAt: deadline, backoff: backoff)
    }

    func checkedHistory(for target: ContainerID) throws -> RestartHistory {
        guard owner == target, try store.restartHistory(target) == history else {
            throw Problem("Restart history changed")
        }
        return history
    }

    func pending() throws -> RestartIntent? {
        guard let owner else { return nil }
        return try store.restartIntent(owner)
    }

    func failedBeforeReplacement() throws -> Bool {
        guard let owner else { return false }
        return try store.failedBeforeReplacement(owner)
    }

    /// A manual stop may have cancelled a stored exit after this controller
    /// last used its timer. Capture that cancellation before replacing it.
    func historyForLaunch(_ reason: LaunchReason) throws -> RestartHistory {
        if case .requested = reason, let owner { return try store.restartHistory(owner) }
        return history
    }

    func resolve(_ attempt: UUID) throws {
        guard let owner else { throw Problem("Missing restart owner") }
        try store.settleRestart(.init(target: owner, expected: .dispatched(attempt)))
    }

    func supersedeIfReplaced(_ request: TransactionID) throws -> Bool {
        guard let owner else { return false }
        return try store.supersedeIfReplaced(.init(target: owner, expected: .requested(request)))
    }

    func cancelRequest(_ request: TransactionID) throws {
        guard let owner else { return }
        try store.settleRestart(.init(target: owner, expected: .requested(request)))
    }


    mutating func resetBackoff() { backoff = RestartBackoff() }

    mutating func started(at instant: ContinuousClock.Instant) {
        schedule.cancel()
        preparationBackoff = RestartBackoff()
        backoff.started(at: instant)
    }

    mutating func restoreBackoff(_ prior: RestartBackoff) { backoff = prior }

    mutating func activate(restoring prior: RestartHistory?) {
        history = prior ?? RestartHistory()
    }

    // Exit persistence and retry delivery have different lifetimes. Cancelling
    // the latter must not acknowledge a failed write.
    mutating func receive(_ exit: GuestExit, for container: ContainerID) throws {
        guard owner == container, pendingExit == nil else { throw Problem("Unexpected exit owner") }
        saving = ExitObligation(observed: exit)
    }

    var canRetryPendingExit: Bool {
        guard let pendingExit, saving?.suppressRetry == false else { return false }
        return policy.shouldRetry(exit: pendingExit.code, retries: history.attempts)
    }

    private func exitUpdate(
        suppressRetry: Bool,
        window: RestartHistory.RetryWindow? = nil
    ) throws -> ExitUpdate {
        guard let owner, let pendingExit else { throw Problem("No pending exit") }
        return ExitUpdate(
            container: owner,
            exit: pendingExit,
            prior: history,
            suppressRetry: suppressRetry,
            window: window
        )
    }

    private func retryWindow(
        for exit: GuestExit,
        after delay: Duration,
        clock: any LifecycleClock
    ) -> RestartHistory.RetryWindow {
        guard policy.shouldRetry(exit: exit.code, retries: history.attempts) else {
            return RestartHistory.RetryWindow(earliest: clock.wallNow, remaining: 0)
        }
        let limit: Int
        if case .onFailure(let maximum?) = policy { limit = maximum } else { limit = Int.max }
        let earliest = clock.wallDeadline(after: delay)
        return RestartHistory.RetryWindow(earliest: earliest, remaining: limit - history.attempts)
    }

    func restorationDeadline(using clock: any LifecycleClock) -> ContinuousClock.Instant {
        let remaining = history.window?.earliest.timeIntervalSince(clock.wallNow) ?? 0
        return clock.now + .seconds(max(0.1, remaining))
    }

    mutating func persistExit(
        suppressRetry: Bool,
        clock: any LifecycleClock = ContinuousClock()
    ) throws -> ContinuousClock.Instant? {
        if suppressRetry { saving?.suppressRetry = true }
        guard let pending = saving else { throw Problem("No pending exit") }
        var proposed = backoff
        let delay = proposed.delay(after: pending.observed.endedAt)
        // A slow commit consumes the delay. A failed transaction retains
        // its witness but starts no policy timer.
        let deadline = clock.now + delay
        let window = pending.window ?? retryWindow(for: pending.observed, after: delay, clock: clock)
        saving?.window = window
        let update = try exitUpdate(suppressRetry: pending.suppressRetry, window: window)
        do {
            history = try store.saveExit(ObservedExit(update: update))
        } catch {
            // COMMIT may have succeeded even when its reply was lost.
            guard let stored = try? store.restartHistory(update.container),
                stored.lastExit == update.exit,
                (try? update.merging(with: stored, manual: stored.phase == .cancelled)) == stored
            else { throw error }
            history = stored
        }

        cancelExitTimer()
        saving = nil
        guard eligibleExit != nil else { return nil }
        backoff = proposed
        return deadline
    }

    mutating func scheduleExitWrite(at now: ContinuousClock.Instant) {
        guard var pending = saving, pending.retryAt == nil else { return }
        pending.retryAt = now + pending.backoff.delay(after: now)
        saving = pending
    }

    mutating func beginExitRetry(_ generation: UUID, at now: ContinuousClock.Instant) -> Bool {
        guard pendingExit?.generation == generation, let due = saving?.retryAt, due <= now else {
            return false
        }
        saving?.retryAt = nil
        return true
    }

    mutating func cancelExitTimer() { saving?.retryAt = nil }

    mutating func withdrawExit(_ generation: UUID?) {
        guard let generation, pendingExit?.generation == generation else { return }
        cancelExitTimer()
        saving = nil
    }

    mutating func flushOnShutdown() throws {
        cancelExitTimer()
        guard pendingExit != nil else { return }
        do {
            _ = try persistExit(suppressRetry: true)
        } catch {
            let writeError = error
            do {
                let update = try exitUpdate(suppressRetry: true, window: saving?.window)
                try store.handoffExit(ObservedExit(update: update))
                saving = nil
            } catch {
                throw Problem("Exit write failed: \(writeError). Handoff failed: \(error)")
            }
            throw Problem("Exit write deferred until startup: \(writeError)")
        }
    }


    mutating func cancelOnShutdown() throws {
        guard let owner, history.unconsumed != nil else { return }
        let saved = try store.restartHistory(owner)
        guard saved.confirmsRetry(from: history) else { throw Problem("Restart owner changed") }
        history = saved
        try update(.cancel)
        schedule.cancel()
    }

    mutating func invalidate() { schedule.cancel() }


    @discardableResult
    mutating func arm(at deadline: ContinuousClock.Instant) -> RestartTicket? {
        guard schedule.kind != .preparing, let owner, let exit = eligibleExit else { return nil }
        let ticket = RestartTicket(container: owner, exit: exit.generation, deadline: deadline)
        schedule = .waiting(ticket)
        return ticket
    }

    func due(_ ticket: RestartTicket, at now: ContinuousClock.Instant) -> Bool {
        ticket.container == owner && ticket.exit == eligibleExit?.generation && schedule.due(ticket, at: now)
    }

    mutating func postpone(_ ticket: RestartTicket, at now: ContinuousClock.Instant) {
        guard due(ticket, at: now) else { return }
        schedule = .deferred(ticket)
    }

    /// A commit can unblock a reservation, but it cannot dispatch it.
    mutating func confirmed(at now: ContinuousClock.Instant) -> RestartTicket? {
        guard let pending = schedule.awaitingCommit else { return nil }
        return arm(at: max(now, pending.deadline))
    }

    mutating func authorize(
        _ ticket: RestartTicket,
        at now: ContinuousClock.Instant,
        awaitingCommit: Bool,
        published: Bool
    ) -> RestartPermit? {
        guard due(ticket, at: now) else { return nil }
        switch RetryDelivery.decide(awaitingCommit: awaitingCommit, published: published) {
        case .waitForCommit:
            schedule = .deferred(ticket)
        case .suppress:
            schedule = .idle
        case .launch:
            schedule = .preparing(ticket)
            return RestartPermit(ticket: ticket)
        }
        return nil
    }

    mutating func preparationFailed(_ ticket: RestartTicket) -> Bool {
        guard case .preparing(let active) = schedule, active == ticket,
            owner == ticket.container, eligibleExit?.generation == ticket.exit
        else { return false }
        schedule = .deferred(ticket)
        return true
    }

    /// Only the journal can establish that dispatch never began. If the
    /// receipt is uncertain or a stop won, keep the attempt consumed.
    mutating func reconcileNonDelivery(_ receipt: LaunchDelivery.Restored) {
        let input = receipt.input
        guard owner == input.record.id, history.dispatched == receipt.attempt else { return }
        history = input.history
        if case .retry(let ticket) = input.reason, eligibleExit?.generation == ticket.exit {
            schedule = .preparing(ticket)
        }
    }


    /// No path can record a dispatch without a current assessment. Lost
    /// replies consume the original exit if the transaction actually committed.
    mutating func reserve(
        _ input: LaunchInput,
        sources: [String: DependencySource] = [:],
        registration: CandidateWriter? = nil,
        attempt: UUID,
        scope: LaunchScope,
        clock: any LifecycleClock,
        command: (any CommandAuthority)?
    ) throws -> LaunchReservation {
        guard owner == input.record.id else { throw Problem("Restart target changed") }
        if case .retry(let ticket) = input.reason {
            guard case .preparing(ticket) = schedule else { throw Problem("Restart permission expired") }
        }
        do {
            let reservation = try scope.reserve(
                input,
                sources: sources,
                registration: registration,
                attempt: attempt,
                clock: clock,
                command: command,
                store: store
            )
            if let saved = reservation.history {
                history = saved
                schedule.cancel()
            }
            return reservation
        } catch {
            if let saved = try? store.restartHistory(input.record.id), saved != history {
                history = saved
                schedule.cancel()
            }
            throw error
        }
    }

    private mutating func update(_ change: RestartEdit.Change) throws {
        guard let owner else { throw Problem("Missing restart owner") }
        let edit = RestartEdit(target: owner, prior: history, change: change)
        let next = try edit.applying(to: history)
        do {
            try store.updateRestart(edit)
        } catch {
            // A lost reply is not permission to repeat a dispatch.
            if let observed = try? store.restartHistory(owner), observed != history {
                history = observed
                if observed == next && observed.dispatched == nil { return }
                schedule.cancel()
            }
            throw error
        }
        history = next
    }
}


extension Restart {
    /// Time is a condition on work held by this owner. A wakeup is never a permit.
    struct Wakeup: Equatable, Sendable {
        enum Event: Equatable, Sendable {
            case save(UUID)
            case prepare(RestartTicket)
            case deliver(RestartTicket)
        }

        let container: ContainerID
        let deadline: ContinuousClock.Instant
        let event: Event
    }

    var wakeup: Wakeup? {
        guard let owner else { return nil }
        if let saving {
            guard let deadline = saving.retryAt else { return nil }
            return Wakeup(container: owner, deadline: deadline, event: .save(saving.observed.generation))
        }
        switch schedule {
        case .waiting(let ticket):
            return Wakeup(container: owner, deadline: ticket.deadline, event: .deliver(ticket))
        case .deferred(let ticket, let retryAt?):
            return Wakeup(container: owner, deadline: retryAt, event: .prepare(ticket))
        case .idle, .preparing, .deferred(_, nil):
            return nil
        }
    }
}


enum RetryDelivery {
    enum Decision: CaseIterable {
        case waitForCommit, suppress, launch
    }

    static func decide(awaitingCommit: Bool, published: Bool) -> Decision {
        if awaitingCommit { return .waitForCommit }
        return published ? .launch : .suppress
    }
}
