/// A checkpoint outlives the writer. Partial progress is local to one
/// recovery attempt. A new attempt reads the checkpoint again.
package enum LogRecovery: String, CaseIterable, Sendable {
    case pending, outputRestored, streamsRestored, clear

    package enum Input: String, CaseIterable, Sendable {
        case read, launch, resume
    }

    package enum Effect: String, CaseIterable, Sendable {
        case restoreOutput, restoreError, clearCheckpoint
    }

    package enum Decision: Equatable, Sendable {
        case allow, deny
        case perform(Effect)
    }

    package init(hasCheckpoint: Bool) {
        self = hasCheckpoint ? .pending : .clear
    }

    package func decide(_ input: Input) -> Decision {
        switch input {
        case .read, .launch:
            return self == .clear ? .allow : .deny
        case .resume:
            switch self {
            case .pending: return .perform(.restoreOutput)
            case .outputRestored: return .perform(.restoreError)
            case .streamsRestored: return .perform(.clearCheckpoint)
            case .clear: return .allow
            }
        }
    }

    @discardableResult
    package mutating func advance(using execute: (Effect) throws -> Void) throws -> Bool {
        guard case .perform(let effect) = decide(.resume) else { return false }
        try execute(effect)

        switch effect {
        case .restoreOutput: self = .outputRestored
        case .restoreError: self = .streamsRestored
        case .clearCheckpoint: self = .clear
        }
        return true
    }
}
