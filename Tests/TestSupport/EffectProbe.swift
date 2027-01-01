/// Only the requested occurrence is interrupted. An "after" loss preserves
/// the effects of the call but prevents its result from reaching the caller.
package struct EffectProbe<Effect: Equatable> {
    package enum Delivery: String, CaseIterable, Sendable {
        case success, before, after
    }

    package struct Interrupted: Error {}

    private let target: Effect
    private let occurrence: Int
    private let delivery: Delivery
    private var matches = 0
    package private(set) var reached = false
    package private(set) var applied = false

    package init(_ target: Effect, delivery: Delivery, occurrence: Int = 1) {
        self.target = target
        self.delivery = delivery
        self.occurrence = occurrence
    }

    package mutating func perform<T>(_ effect: Effect, _ operation: () throws -> T) throws -> T {
        guard effect == target else { return try operation() }
        matches += 1
        guard matches == occurrence else { return try operation() }
        reached = true
        if delivery == .before { throw Interrupted() }

        let result = try operation()
        applied = true
        if delivery == .after { throw Interrupted() }
        return result
    }
}
