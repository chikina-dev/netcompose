/// Logical removal ends when the name index and the retirement journal
/// change together. Purging the retired ID has a separate owner.
package enum DiskRemoval: String, CaseIterable, Sendable {
    case indexed, deleting, moved, released, conflict

    package enum Input: String, CaseIterable, Sendable {
        case remove, resume
    }

    package enum Effect: String, CaseIterable, Sendable {
        case recordDeletion, moveDisk, transferOwnership
    }

    package enum Decision: Equatable, Sendable {
        case done, reject
        case perform(Effect)
    }

    package init(deleting: Bool, live: Bool, moved: Bool) {
        switch (deleting, live, moved) {
        case (false, true, false): self = .indexed
        case (true, true, false): self = .deleting
        case (true, false, true): self = .moved
        default: self = .conflict
        }
    }

    package func decide(_ input: Input) -> Decision {
        switch self {
        case .indexed: input == .remove ? .perform(.recordDeletion) : .done
        case .deleting: .perform(.moveDisk)
        case .moved: .perform(.transferOwnership)
        case .released: .done
        case .conflict: .reject
        }
    }

    @discardableResult
    package mutating func advance(_ input: Input, using execute: (Effect) throws -> Void) throws -> Bool {
        switch decide(input) {
        case .done: return false
        case .reject: throw Problem("Cannot establish disk ownership")
        case .perform(let effect):
            try execute(effect)
            switch effect {
            case .recordDeletion: self = .deleting
            case .moveDisk: self = .moved
            case .transferOwnership: self = .released
            }
            return true
        }
    }
}
