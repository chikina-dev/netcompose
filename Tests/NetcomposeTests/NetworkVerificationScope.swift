#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum SessionVerificationScope: NodeContract {
    typealias State = NetworkReadiness
    typealias Input = State.Input
    typealias Effect = State.Effect
    static let name = "network.session"
    static let mutation = "mutation/network.session -> never mutate before reservation recovery"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.unclaimed, .recover): .write(.handoff, next: .owned)
        case (.owned, .recover): .write(.retireBuilder, next: .builderCleared)
        case (.builderCleared, .recover): .write(.restoreReservations, next: .ready)
        case (.unclaimed, .mutate), (.owned, .mutate), (.builderCleared, .mutate): .deny
        case (.ready, .mutate), (.ready, .recover), (_, .observe): .allow
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        guard delivery == .success else { return .unclaimed }
        switch effect {
        case .handoff: return .owned
        case .retireBuilder: return .builderCleared
        case .restoreReservations: return .ready
        }
    }
}


enum AttachmentVerificationScope: NodeContract {
    typealias State = AttachmentLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect
    static let name = "network.attachment"
    static let mutation = "mutation/network.attachment -> never publish a foreign generation"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.detached, .attach): .write(.bind, next: .attached)
        case (.attached, .activate): .write(.publish, next: .active)
        case (.active, .detach), (.attached, .detach): .write(.unbind, next: .detached)
        case (.detached, .release), (.attached, .attach), (.active, .attach), (.active, .activate): .allow
        case (.detached, .activate), (.detached, .detach), (.active, .release), (.attached, .release),
            (.detached, .stale), (.attached, .stale), (.active, .stale):
            .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .bind: return .attached
        case .publish: return .active
        case .unbind: return .detached
        }
    }
}
