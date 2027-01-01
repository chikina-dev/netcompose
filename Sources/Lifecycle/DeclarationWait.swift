import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import Synchronization

/// A notification only invalidates the last observation. The waiter must inspect again.
package final class DeclarationEvents: Sendable {
    private typealias Waiters = [UUID: AsyncStream<Void>.Continuation]
    private let waiters = Mutex([TransactionID: Waiters]())

    package func resolved(_ transaction: TransactionID) {
        let subscribers = waiters.withLock { $0.removeValue(forKey: transaction) ?? [:] }
        for subscriber in subscribers.values {
            subscriber.yield()
            subscriber.finish()
        }
    }

    func wait(
        for transaction: TransactionID,
        until deadline: ContinuousClock.Instant,
        clock: any LifecycleClock,
        networks: any NetworkService
    ) async throws -> Bool {
        let identifier = UUID()
        let (notifications, subscriber) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters.withLock { $0[transaction, default: [:]][identifier] = subscriber }
        defer {
            waiters.withLock { storage in
                storage[transaction]?[identifier] = nil
                if storage[transaction]?.isEmpty == true { storage[transaction] = nil }
            }
            subscriber.finish()
        }

        let poll = min(deadline, clock.now + .seconds(1))
        let latest = try await networks.perform(.inspect)
        guard latest.transactions[transaction] != nil else { return true }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in notifications { return }
                try Task.checkCancellation()
            }
            if poll < deadline {
                group.addTask { try await clock.sleep(until: poll, tolerance: nil) }
            }
            group.addTask {
                try await clock.sleep(until: deadline, tolerance: nil)
                throw Problem("Timed out waiting for network change \(transaction)")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
        return false
    }
}


/// New allocation work has one deadline across observations, the journal
/// and dispatch. A release that outlives it has its own durable authority.
struct AllocationWindow: Sendable {
    let clock: any LifecycleClock
    fileprivate(set) var deadline: ContinuousClock.Instant?
    private let command: (any CommandAuthority)?
    let writer: CandidateWriter?
    private let origin: Controller.VMDeclaration?

    init(clock: any LifecycleClock, command: (any CommandAuthority)?, writer: CandidateWriter? = nil) {
        self.clock = clock
        self.command = command
        self.writer = writer
        origin = nil
        deadline = command?.deadline
    }

    init(clock: any LifecycleClock, dispatch: Controller.VMDeclaration, registration: CandidateWriter?) {
        self.clock = clock
        command = dispatch.command
        deadline = dispatch.command?.deadline
        writer = registration
        origin = dispatch
    }

    /// A newer revision can already describe a stop. The retry's source
    /// must still be present in the transaction that reserves the lease.
    func validateOrigin(
        target: ContainerID,
        stopped: Bool,
        history: RestartHistory?,
        demand: RestartIntent?
    ) throws {
        guard let origin else { return }
        guard origin.record.id == target, origin.record.manuallyStopped == stopped else {
            throw Problem("Allocation owner changed")
        }
        switch origin.reason {
        case .retry(let ticket):
            guard !stopped, demand == nil, history?.unconsumed?.generation == ticket.exit else {
                throw Problem("Allocation retry superseded")
            }
        case .replacement(let attempt):
            guard !stopped, demand == .dispatched(attempt), history?.dispatched == attempt else {
                throw Problem("Allocation replacement superseded")
            }
        case .start, .up, .requested, .policy:
            break
        }
    }

    /// Every writer takes registration, command, then SQLite. A database
    /// callback may inspect its snapshot and clock, never reacquire a lock.
    func authorized<Value>(for owner: Owner, _ body: () throws -> Value) throws -> Value {
        func admitted() throws -> Value {
            if let command { return try command.withAllocation(for: owner, body) }
            return try body()
        }
        if let writer { return try writer.withRegistration(admitted) }
        return try admitted()
    }

    func validate() throws {
        try writer?.withRegistration {}
        try command?.check()
        try validateTime()
    }

    func validateTime() throws {
        try Task.checkCancellation()
        if let deadline, clock.now >= deadline { throw ExpiredLaunchWindow() }
    }
}


struct DeclarationWait {
    let events: DeclarationEvents
    private(set) var window: AllocationWindow
    private var clock: any LifecycleClock { window.clock }

    func validate() throws { try window.validate() }

    mutating func resolve(_ transaction: TransactionID, networks: any NetworkService) async throws {
        let limit = window.deadline ?? clock.now + .seconds(30)
        window.deadline = limit
        // A pending declaration is a real blocker. Its timeout does not
        // permit an immediate retry just because the launch window also ended.
        repeat {
            try Task.checkCancellation()
            guard clock.now < limit else { throw Problem("Network change wait expired") }
        } while try await !events.wait(for: transaction, until: limit, clock: clock, networks: networks)
        try validate()
    }
}
