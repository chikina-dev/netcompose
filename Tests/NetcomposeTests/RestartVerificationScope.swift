#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum RestartVerificationScope: NodeContract {
    typealias State = RestartLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect
    static let name = "restart.history"
    static let mutation = "mutation/restart.history -> never consume one exit twice"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.fresh, .exit), (.dispatched, .exit): .write(.recordExit, next: .exited)
        case (.exited, .dispatch): .write(.consumeExit, next: .dispatched)
        case (.dispatched, .replace): .write(.replaceAttempt, next: .dispatched)
        case (.fresh, .cancel), (.exited, .cancel), (.dispatched, .cancel):
            .write(.invalidate, next: .cancelled)
        case (.cancelled, .cancel): .allow
        case (.fresh, .dispatch), (.fresh, .replace), (.exited, .exit), (.exited, .replace),
            (.dispatched, .dispatch), (.cancelled, .exit), (.cancelled, .dispatch), (.cancelled, .replace),
            (_, .stale):
            .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .recordExit: return .exited
        case .consumeExit, .replaceAttempt: return .dispatched
        case .invalidate: return .cancelled
        }
    }
}
