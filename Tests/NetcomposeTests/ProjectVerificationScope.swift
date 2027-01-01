#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum ProjectVerificationScope: NodeContract {
    typealias State = NameLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "project.name"
    static let mutation = "mutation/project.name -> never reserve an assigned name"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch input {
        case .reserve: state == .vacant ? .write(.reserve, next: .reserved) : .deny
        case .commit: state == .reserved ? .write(.assign, next: .assigned) : .deny
        case .abort: state == .reserved ? .write(.cancel, next: .vacant) : .deny
        case .release: state == .assigned ? .write(.release, next: .vacant) : .deny
        case .stale: .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        if delivery == .before { return state }
        switch effect {
        case .reserve: return .reserved
        case .assign: return .assigned
        case .cancel, .release: return .vacant
        }
    }
}
