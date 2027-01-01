#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum StopVerificationScope: NodeContract {
    typealias State = StopIntent
    typealias Input = State.Input
    typealias Effect = State.Effect
    static let name = "controller.stop"
    static let mutation = "mutation/controller.stop -> reject a stale stop acknowledgement"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch input {
        case .stale: .deny
        case .interrupt: .write(.fence, next: .interrupting)
        case .acknowledge:
            state == .interrupting ? .write(.confirm, next: .interrupted) : .deny
        case .saveFailed:
            state == .unsaved ? .allow : .write(.retain, next: .unsaved)
        case .saved:
            state == .none ? .allow : .write(.clear, next: .none)
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .fence: return .interrupting
        case .confirm: return .interrupted
        case .retain: return .unsaved
        case .clear: return .none
        }
    }
}
