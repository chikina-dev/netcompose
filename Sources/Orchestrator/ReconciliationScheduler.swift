import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// A wakeup names the owner to inspect. It carries no permission to act.
enum ReconciliationTarget: Hashable, Sendable {
    case operation(UUID)
    case submission(UUID)
    case exclusion(UUID)
    case container(Owner, ContainerID)
    case project(String, ProjectID)
    case transaction(String, TransactionID)
    case unverifiedContainer(Owner, ContainerID)
    case unverifiedAllocation(AllocationKey)
    case staging(ContainerID, TransactionID)
    case retirement(RetiredDiskKey)
    case allocation(AllocationKey)
    case networkNotice(PendingAcknowledgement)
    case guestNames(Owner, UUID)
    case retiredNetwork(String, SubnetRelease)
    case home
    case localRestoration
    case remoteTransactions
    case shutdownReview(UUID?, Int)
}

enum InventoryScan: CaseIterable, Sendable {
    case memory, durable

    var interval: Duration {
        switch self {
        case .memory: .seconds(30)
        case .durable: .seconds(300)
        }
    }
}


/// While a target is being inspected, later changes take precedence over
/// the result of that inspection. Deadlines for unrelated targets remain live.
struct Schedule<Key: Hashable & Sendable> {
    typealias Instant = ContinuousClock.Instant

    struct Ticket: Equatable, Sendable {
        let key: Key
        fileprivate let id = UUID()
    }

    private enum Update {
        case unchanged
        case replace(Instant?)
    }

    private enum Slot {
        case waiting(Instant)
        case inspecting(Ticket, Update)
    }

    private var slots = [Key: Slot]()

    var next: Instant? {
        slots.values.compactMap { slot -> Instant? in
            guard case .waiting(let deadline) = slot else { return nil }
            return deadline
        }.min()
    }

    mutating func request(_ key: Key, at deadline: Instant) {
        switch slots[key] {
        case .waiting(let current), .inspecting(_, .replace(.some(let current))):
            if current <= deadline { return }
        default: break
        }
        replace(key, at: deadline)
    }

    mutating func replace(_ key: Key, at deadline: Instant?) {
        if case .inspecting(let ticket, _) = slots[key] {
            slots[key] = .inspecting(ticket, .replace(deadline))
        } else {
            slots[key] = deadline.map(Slot.waiting)
        }
    }

    mutating func takeDue(at now: Instant) -> [Ticket] {
        let due = slots.compactMap { key, slot -> Ticket? in
            guard case .waiting(let deadline) = slot, deadline <= now else { return nil }
            return Ticket(key: key)
        }
        for ticket in due {
            slots[ticket.key] = .inspecting(ticket, .unchanged)
        }
        return due
    }

    mutating func finish(_ ticket: Ticket, next: Instant?) {
        guard case .inspecting(ticket, let update) = slots[ticket.key] else { return }
        switch update {
        case .unchanged: slots[ticket.key] = next.map(Slot.waiting)
        case .replace(let newer): slots[ticket.key] = newer.map(Slot.waiting)
        }
    }
}


/// One sleep for the whole schedule. Individual inspections can suspend
/// independently. The owner is consulted again on every delivery.
actor ReconciliationScheduler {
    typealias Instant = ContinuousClock.Instant
    typealias Inspect = @Sendable (ReconciliationTarget) async -> Instant?
    typealias Discover = @Sendable (InventoryScan) async -> Set<ReconciliationTarget>

    private enum Key: Hashable {
        case target(ReconciliationTarget)
        case scan(InventoryScan)
    }

    private struct Wakeup {
        let id: UUID
        let deadline: Instant
        let task: Task<Void, Never>
    }

    private let clock: any LifecycleClock
    private let tasks: TaskScope
    private let inspect: Inspect
    private let discover: Discover
    private var schedule = Schedule<Key>()
    private var wakeup: Wakeup?

    init(
        clock: any LifecycleClock,
        tasks: TaskScope,
        discover: @escaping Discover,
        inspect: @escaping Inspect
    ) {
        self.clock = clock
        self.tasks = tasks
        self.inspect = inspect
        self.discover = discover
    }

    func start() {
        let now = clock.now
        for scan in InventoryScan.allCases {
            schedule.request(.scan(scan), at: now + scan.interval)
        }
        arm()
    }

    func request(_ target: ReconciliationTarget, at deadline: Instant? = nil) {
        schedule.request(.target(target), at: deadline ?? clock.now)
        arm()
    }

    func replace(_ target: ReconciliationTarget, at deadline: Instant?) {
        schedule.replace(.target(target), at: deadline)
        arm()
    }


    private func arm() {
        let next = schedule.next
        guard next != wakeup?.deadline else { return }
        wakeup?.task.cancel()
        wakeup = nil
        guard let next else { return }

        let id = UUID()
        guard
            let task = tasks.track({ [weak self, clock] in
                do {
                    try await clock.sleep(until: next, tolerance: nil)
                    try Task.checkCancellation()
                    await self?.wake(id)
                } catch { return }
            })
        else { return }
        wakeup = Wakeup(id: id, deadline: next, task: task)
    }

    private func wake(_ id: UUID) {
        guard wakeup?.id == id else { return }
        wakeup = nil
        for ticket in schedule.takeDue(at: clock.now) {
            tasks.track { [weak self] in await self?.deliver(ticket) }
        }
        arm()
    }

    private func deliver(_ ticket: Schedule<Key>.Ticket) async {
        guard !Task.isCancelled else { return }
        switch ticket.key {
        case .target(let target):
            let next = await inspect(target)
            schedule.finish(ticket, next: next)
        case .scan(let scan):
            let targets = await discover(scan)
            let now = clock.now
            schedule.finish(ticket, next: now + scan.interval)
            for target in targets { schedule.request(.target(target), at: now) }
        }
        arm()
    }
}
