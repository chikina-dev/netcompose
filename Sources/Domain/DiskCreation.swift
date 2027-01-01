/// Publication here is the rename of an indexed directory. Activation of
/// the container is a separate, later decision.
package enum DiskCreation: String, CaseIterable, Sendable {
    case empty, staged, unpacked, configured, registered, prepared
    case abandoned, conflict

    package enum Input: String, CaseIterable, Sendable { case prepare, recover }
    package enum Effect: String, CaseIterable, Sendable {
        case createStage, unpack, writeConfiguration, register, publish, discardStage
    }

    package enum Decision: Equatable {
        case done, reject
        case perform(Effect)
    }

    /// After losing the creator, only the durable index can authorize a rename.
    package init(indexed: Bool, staged: Bool, published: Bool) {
        switch (indexed, staged, published) {
        case (false, false, false): self = .empty
        case (false, true, false): self = .abandoned
        case (true, true, false): self = .registered
        case (true, false, true): self = .prepared
        default: self = .conflict
        }
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.empty, .prepare): .perform(.createStage)
        case (.staged, .prepare): .perform(.unpack)
        case (.unpacked, .prepare): .perform(.writeConfiguration)
        case (.configured, .prepare): .perform(.register)
        case (.registered, _): .perform(.publish)
        case (.prepared, _), (.empty, .recover): .done
        case (.abandoned, .recover): .perform(.discardStage)
        case (.staged, .recover), (.unpacked, .recover), (.configured, .recover),
            (.abandoned, .prepare), (.conflict, _):
            .reject
        }
    }

    package mutating func confirm(_ effect: Effect, for input: Input) throws {
        guard decide(input) == .perform(effect) else { throw Problem("Unexpected disk creation step") }
        switch effect {
        case .createStage: self = .staged
        case .unpack: self = .unpacked
        case .writeConfiguration: self = .configured
        case .register: self = .registered
        case .publish: self = .prepared
        case .discardStage: self = .empty
        }
    }
}
