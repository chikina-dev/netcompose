/// Only a verified management session can admit ordinary network writes.
package enum NetworkReadiness: String, CaseIterable, Sendable {
    case unclaimed, owned, builderCleared, ready

    package enum Input: String, CaseIterable, Sendable { case observe, recover, mutate }
    package enum Effect: String, CaseIterable, Sendable { case handoff, retireBuilder, restoreReservations }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (_, .observe), (.ready, _): .allow
        case (_, .mutate): .reject
        case (.unclaimed, .recover): .perform(.handoff)
        case (.owned, .recover): .perform(.retireBuilder)
        case (.builderCleared, .recover): .perform(.restoreReservations)
        }
    }

    package mutating func confirm(_ effect: Effect) throws {
        guard decide(.recover) == .perform(effect) else { throw Problem("Out-of-order network recovery") }
        switch effect {
        case .handoff: self = .owned
        case .retireBuilder: self = .builderCleared
        case .restoreReservations: self = .ready
        }
    }
}
