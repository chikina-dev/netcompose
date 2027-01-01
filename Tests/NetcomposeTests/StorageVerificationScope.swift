#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum LogVerificationScope: NodeContract {
    typealias State = LogRecovery
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "storage.logs"
    static let mutation = "mutation/storage.logs -> deny early publication"

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        effect == .clearCheckpoint && delivery == .after ? .clear : .pending
    }

    static func expected(_ state: LogRecovery, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.clear, .read), (.clear, .launch), (.clear, .resume): .allow
        case (.pending, .read), (.pending, .launch),
            (.outputRestored, .read), (.outputRestored, .launch),
            (.streamsRestored, .read), (.streamsRestored, .launch):
            .deny
        case (.pending, .resume): .write(.restoreOutput, next: .outputRestored)
        case (.outputRestored, .resume): .write(.restoreError, next: .streamsRestored)
        case (.streamsRestored, .resume): .write(.clearCheckpoint, next: .clear)
        }
    }
}


enum RemovalVerificationScope: NodeContract {
    typealias State = DiskRemoval
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "storage.removal"
    static let mutation = "mutation/storage.removal -> refuse conflicting locations"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.indexed, .remove): .write(.recordDeletion, next: .deleting)
        case (.indexed, .resume): .allow
        case (.deleting, .remove), (.deleting, .resume): .write(.moveDisk, next: .moved)
        case (.moved, .remove), (.moved, .resume): .write(.transferOwnership, next: .released)
        case (.released, .remove), (.released, .resume): .allow
        case (.conflict, .remove), (.conflict, .resume): .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .recordDeletion: return .deleting
        case .moveDisk: return .moved
        case .transferOwnership: return .released
        }
    }
}


enum CreationVerificationScope: NodeContract {
    typealias State = DiskCreation
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "storage.creation"
    static let mutation = "mutation/storage.creation -> never publish an unregistered disk"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.empty, .prepare): .write(.createStage, next: .staged)
        case (.staged, .prepare): .write(.unpack, next: .unpacked)
        case (.unpacked, .prepare): .write(.writeConfiguration, next: .configured)
        case (.configured, .prepare): .write(.register, next: .registered)
        case (.registered, .prepare), (.registered, .recover): .write(.publish, next: .prepared)
        case (.abandoned, .recover): .write(.discardStage, next: .empty)
        case (.empty, .recover), (.prepared, .recover), (.prepared, .prepare): .allow
        case (.conflict, .prepare), (.conflict, .recover), (.abandoned, .prepare),
            (.staged, .recover), (.unpacked, .recover), (.configured, .recover):
            .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        switch effect {
        case .createStage: delivery == .before ? .empty : .abandoned
        case .unpack, .writeConfiguration: .abandoned
        case .register: delivery == .before ? .abandoned : .registered
        case .publish: delivery == .before ? .registered : .prepared
        case .discardStage: delivery == .before ? .abandoned : .empty
        }
    }
}


enum PurgeVerificationScope: NodeContract {
    typealias State = DiskPurge
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "storage.purge"
    static let mutation = "mutation/storage.purge -> never unlink a conflicting disk"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.retired, .resume): .write(.unlink, next: .unlinked)
        case (.unlinked, .resume): .write(.forget, next: .complete)
        case (.retired, .inspect), (.unlinked, .inspect), (.complete, .inspect), (.complete, .resume): .allow
        case (.conflict, .inspect), (.conflict, .resume): .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .unlink: return .unlinked
        case .forget: return .complete
        }
    }
}
