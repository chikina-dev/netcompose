#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum ActivationVerificationScope: NodeContract {
    typealias State = ActivationLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "activation.launch"
    static let mutation = "mutation/activation.launch -> reject publication without a decision"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch input {
        case .loseDecision:
            switch state {
            case .staged: .write(.hold, next: .undecided)
            case .undecided: .allow
            case .reverting, .committed, .published, .rolledBack: .deny
            }
        case .commit:
            switch state {
            case .staged, .undecided: .write(.adopt, next: .committed)
            case .committed, .published: .allow
            case .reverting, .rolledBack: .deny
            }
        case .abort:
            switch state {
            case .staged, .undecided: .write(.withdraw, next: .reverting)
            case .reverting, .rolledBack: .allow
            case .committed, .published: .deny
            }
        case .publish:
            switch state {
            case .committed: .write(.expose, next: .published)
            case .published: .allow
            case .staged, .undecided, .reverting, .rolledBack: .deny
            }
        case .retire:
            switch state {
            case .reverting: .write(.finishRollback, next: .rolledBack)
            case .rolledBack: .allow
            case .staged, .undecided, .committed, .published: .deny
            }
        case .stale: .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .hold: return .undecided
        case .adopt: return .committed
        case .withdraw: return .reverting
        case .expose: return .published
        case .finishRollback: return .rolledBack
        }
    }
}
