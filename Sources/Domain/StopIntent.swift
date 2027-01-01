/// Stop may interrupt a restart before it can acquire the mutation slot.
/// Its persistence result is independent of the VM shutdown result.
package enum StopIntent: String, CaseIterable, Sendable {
    case none, unsaved, interrupting, interrupted

    package var needsWrite: Bool { self == .unsaved || self == .interrupting }
    package var interruptsRestart: Bool { self == .interrupting || self == .interrupted }

    package enum Input: String, CaseIterable, Sendable {
        case interrupt, acknowledge, saveFailed, saved, stale
    }

    package enum Effect: String, CaseIterable, Sendable {
        case fence, confirm, retain, clear
    }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (_, .interrupt): .perform(.fence)
        case (.interrupting, .acknowledge): .perform(.confirm)
        case (_, .stale), (_, .acknowledge): .reject
        case (.none, .saved), (.unsaved, .saveFailed): .allow
        case (_, .saveFailed): .perform(.retain)
        case (_, .saved): .perform(.clear)
        }
    }

    @discardableResult
    package mutating func apply(_ input: Input) -> Bool {
        switch decide(input) {
        case .reject: return false
        case .allow: return true
        case .perform(let effect):
            switch effect {
            case .fence: self = .interrupting
            case .confirm: self = .interrupted
            case .retain: self = .unsaved
            case .clear: self = .none
            }
            return true
        }
    }
}
