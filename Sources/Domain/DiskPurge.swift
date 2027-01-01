/// The name has already been released. Cleanup owns only the journaled ID.
package enum DiskPurge: String, CaseIterable, Sendable {
    case retired, unlinked, complete, conflict

    package enum Input: String, CaseIterable, Sendable { case resume, inspect }
    package enum Effect: String, CaseIterable, Sendable { case unlink, forget }
    package enum Decision: Equatable {
        case done, reject
        case perform(Effect)
    }

    package init(journaled: Bool, live: Bool, trash: Bool) {
        switch (journaled, live, trash) {
        case (true, false, true): self = .retired
        case (true, false, false): self = .unlinked
        case (false, false, false): self = .complete
        default: self = .conflict
        }
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.conflict, _): .reject
        case (_, .inspect), (.complete, .resume): .done
        case (.retired, .resume): .perform(.unlink)
        case (.unlinked, .resume): .perform(.forget)
        }
    }

    @discardableResult
    package mutating func advance(using execute: (Effect) throws -> Void) throws -> Bool {
        switch decide(.resume) {
        case .reject: throw Problem("Retired disk has an unexpected live path")
        case .done: return false
        case .perform(let effect):
            try execute(effect)
            switch effect {
            case .unlink: self = .unlinked
            case .forget: self = .complete
            }
            return true
        }
    }
}
