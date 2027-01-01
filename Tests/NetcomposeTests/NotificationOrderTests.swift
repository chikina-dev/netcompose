import Foundation
import TestModel
import Testing

@testable import Orchestrator

private typealias Event = TestModel.NoticeEvent
private typealias Owner = Event.Owner

/// Probe a copy of the real schedule. Finishing the original ticket on a
/// second copy reveals a queued replacement hidden during inspection.
private struct Inspection {
    typealias Time = ContinuousClock.Instant
    private let now = Time.now
    private let ticket: Schedule<Owner>.Ticket
    private var queue: Schedule<Owner>

    init() throws {
        var initial = Schedule<Owner>()
        initial.request(.subject, at: now)
        let due = initial.takeDue(at: now)
        ticket = try #require(due.first)
        queue = initial
    }

    struct View: Equatable {
        let visible: [Owner: Time]
        let afterCompletion: [Owner: Time]
        let inspecting: Bool

        func changed(from before: Self) -> Set<Owner> {
            Set(
                Owner.allCases.filter {
                    visible[$0] != before.visible[$0] || afterCompletion[$0] != before.afterCompletion[$0]
                        || ($0 == .subject && inspecting != before.inspecting)
                }
            )
        }
    }

    private func deadlines(_ input: Schedule<Owner>) throws -> [Owner: Time] {
        var copy = input
        var result = [Owner: Time]()
        while let time = copy.next {
            let due = copy.takeDue(at: time)
            guard !due.isEmpty else { throw ObligationInvariant.progress }
            for item in due {
                guard result.updateValue(time, forKey: item.key) == nil else {
                    throw ObligationInvariant.exclusive
                }
            }
        }
        return result
    }

    func observe() throws -> View {
        var complete = queue
        complete.finish(ticket, next: now + .seconds(10))
        // A request for a key under inspection cannot be delivered yet.
        var test = queue
        test.request(.subject, at: now)
        let inspecting = test.takeDue(at: now).isEmpty
        return try View(
            visible: deadlines(queue),
            afterCompletion: deadlines(complete),
            inspecting: inspecting
        )
    }

    struct Effect: Equatable {
        let access: Event.Access
        let changed: Set<Owner>
        let reported: Time?
    }

    /// Record the keys actually passed across the scheduling boundary plus
    /// any other owner whose observed reservation or authority changed.
    mutating func perform(_ event: Event) throws -> Effect {
        let before = try observe()
        var reported: Time?
        let keys: Set<Owner>
        switch event {
        case .finish:
            keys = [ticket.key]
            queue.finish(ticket, next: now + .seconds(10))
        case .cancel:
            let key = Owner.subject
            keys = [key]
            queue.replace(key, at: nil)
        case .replace, .peer:
            let key = event == .peer ? Owner.sibling : .subject
            keys = [key]
            queue.request(key, at: now + .seconds(event == .peer ? 1 : 3))
        case .inspect:
            keys = Set(Owner.allCases)
            reported = queue.next
        }
        let changed = try observe().changed(from: before)
        let access = Event.Access(reads: keys, writes: changed.union(event == .inspect ? [] : keys))
        guard event.access.covers(access) else { throw ObligationInvariant.isolated }
        return Effect(access: access, changed: changed, reported: reported)
    }

    func verifyOrder(_ order: [Event]) throws -> [Event: Effect] {
        var actual = self
        var effects = [Event: Effect]()
        var pending: Time?
        var finished = false
        var written = false
        var sibling: Time?
        for event in order {
            let effect = try actual.perform(event)
            effects[event] = effect
            switch event {
            case .finish:
                finished = true
                if !written { pending = now + .seconds(10) }
            case .cancel:
                written = true
                pending = nil
            case .replace:
                written = true
                pending = now + .seconds(3)
            case .peer: sibling = now + .seconds(1)
            case .inspect:
                let expected = [finished ? pending : nil, sibling].compactMap { $0 }.min()
                guard effect.reported == expected else { throw ObligationInvariant.complete }
            }
            let view = try actual.observe()
            guard view.inspecting == !finished, view.visible[.subject] == (finished ? pending : nil),
                view.visible[.sibling] == sibling, view.afterCompletion[.sibling] == sibling,
                view.afterCompletion[.subject] == (written ? pending : now + .seconds(10))
            else { throw ObligationInvariant.retained }
        }
        return effects
    }

    /// A swap is legal only at a reachable prefix. Check both orders,
    /// including their intermediate effects, before using the reduction.
    func checkSwap(_ a: Event, _ b: Event) throws {
        var forward = self
        var reverse = self
        let left = try forward.perform(a)
        let right = try forward.perform(b)
        let reversedRight = try reverse.perform(b)
        let reversedLeft = try reverse.perform(a)
        guard left.access.independent(of: right.access),
            left == reversedLeft, right == reversedRight,
            try forward.observe() == reverse.observe()
        else { throw ObligationInvariant.isolated }
    }
}


struct NotificationOrderTests {
    @Test func independencePreservesEveryObservedPrefix() throws {
        let initial = try Inspection()
        let orders = Event.orders
        try #require(Set(orders).count == 120)
        var measured = [[Event]: [Event: Inspection.Effect]]()
        var swaps = [[Event]: [[Event]]]()
        var swapped = 0
        for order in orders {
            let trial = try Evidence.Trial([Event.rule(order)])
            measured[order] = try initial.verifyOrder(order)
            var prefix = initial
            for offset in order.indices.dropLast() {
                let a = order[offset]
                let b = order[offset + 1]
                if a.access.independent(of: b.access) {
                    try prefix.checkSwap(a, b)
                    var neighbor = order
                    neighbor.swapAt(offset, offset + 1)
                    swaps[order, default: []].append(neighbor)
                    swapped += 1
                }
                _ = try prefix.perform(a)
            }
            try trial.finish(.passed)
        }

        // The connected components of *verified* swaps must be exactly
        // the independently declared partition, including all read results.
        let representatives = Dictionary(grouping: orders, by: Event.representative)
        for (root, group) in representatives {
            var seen: Set<[Event]> = [root]
            var queue = [root]
            while let order = queue.popLast() {
                try #require(measured[order] == measured[root])
                for next in swaps[order, default: []] where seen.insert(next).inserted {
                    queue.append(next)
                }
            }
            try #require(seen == Set(group))
        }
        try #require(swapped == 144 && representatives.count == 48)
        print(
            "Notification order: \(orders.count) orders, \(swapped) checked swaps, \(representatives.count) classes"
        )
    }

    @Test func undeclaredAccessCannotJustifyReduction() throws {
        let trial = try Evidence.Trial(["boundary/constructed/noticeOrder -> reject undeclared access"])
        let narrow = Event.Access(reads: [.subject], writes: [])
        try #require(!narrow.covers(Event.inspect.access))
        try #require(!narrow.covers(Event.cancel.access))
        try #require(!Event.finish.access.independent(of: Event.cancel.access))
        try #require(!Event.peer.access.independent(of: Event.inspect.access))
        try trial.finish(.passed)
    }
}
