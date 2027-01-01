#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum DaemonVerificationScope: NodeContract {
    typealias State = DaemonLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect
    static let name = "daemon.admission"
    static let mutation = "mutation/daemon.admission -> never admit a request during shutdown"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch input {
        case .classified:
            state == .starting ? .write(.open, next: .serving) : .deny
        case .request:
            state == .serving ? .allow : .deny
        case .shutdown:
            switch state {
            case .starting, .serving: .write(.close, next: .draining)
            case .draining, .stopped: .allow
            }
        case .drained:
            switch state {
            case .starting, .serving: .deny
            case .draining: .write(.finish, next: .stopped)
            case .stopped: .allow
            }
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .open: return .serving
        case .close: return .draining
        case .finish: return .stopped
        }
    }
}
