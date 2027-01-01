/// A durable decision is irreversible. Publication and compensation each
/// need their own completion evidence and can fail after the decision.
package enum ActivationLifecycle: String, CaseIterable, Sendable {
    case staged, undecided, committed, reverting, published, rolledBack

    package enum Input: String, CaseIterable, Sendable {
        case loseDecision, commit, abort, publish, retire, stale
    }

    package enum Effect: String, CaseIterable, Sendable {
        case hold, adopt, withdraw, expose, finishRollback
    }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package enum Outcome: Equatable, Sendable { case pending, published, rolledBack }

    package var outcome: Outcome {
        switch self {
        case .published: .published
        case .rolledBack: .rolledBack
        case .staged, .undecided, .committed, .reverting: .pending
        }
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.staged, .loseDecision): .perform(.hold)
        case (.staged, .commit), (.undecided, .commit): .perform(.adopt)
        case (.staged, .abort), (.undecided, .abort): .perform(.withdraw)
        case (.committed, .publish): .perform(.expose)
        case (.reverting, .retire): .perform(.finishRollback)
        case (.undecided, .loseDecision), (.committed, .commit), (.reverting, .abort),
            (.published, .commit), (.published, .publish), (.rolledBack, .abort), (.rolledBack, .retire):
            .allow
        default: .reject
        }
    }

    package mutating func apply(_ input: Input) throws {
        switch decide(input) {
        case .allow: return
        case .reject: throw Problem("Invalid activation transition: \(self) + \(input)")
        case .perform(let effect):
            switch effect {
            case .hold: self = .undecided
            case .adopt: self = .committed
            case .withdraw: self = .reverting
            case .expose: self = .published
            case .finishRollback: self = .rolledBack
            }
        }
    }
}
