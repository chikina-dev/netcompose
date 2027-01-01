#if !STANDALONE_SCOPE
    import Domain
    import TestSupport
#endif

enum RuntimeVerificationScope: NodeContract {
    typealias State = RuntimeLifecycle
    typealias Input = State.Input
    typealias Effect = State.Effect

    static let name = "runtime.vm"
    static let mutation = "mutation/runtime.vm -> never execute while stop is unconfirmed"

    static func expected(_ state: State, _ input: Input) -> Expectation {
        switch (state, input) {
        case (.empty, .launch): .write(.launch, next: .running)
        case (.running, .stop), (.running, .exit), (.blocked, .stop): .write(.stop, next: .empty)
        case (.running, .execute): .allow
        case (.empty, .stop), (.empty, .exit), (.empty, .execute),
            (.running, .launch), (.blocked, .launch), (.blocked, .execute), (.blocked, .exit),
            (.empty, .stale), (.running, .stale), (.blocked, .stale):
            .deny
        }
    }

    static func reopened(_ state: State, after effect: Effect, delivery: Delivery) -> State {
        switch (effect, delivery) {
        case (.launch, .success): .running
        case (.launch, .before), (.stop, .success): .empty
        // A lost launch reply is combined with an unsuccessful first cleanup.
        case (.launch, .after), (.stop, .before), (.stop, .after): .blocked
        }
    }
}
