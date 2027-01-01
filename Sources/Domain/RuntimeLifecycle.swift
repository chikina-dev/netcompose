/// Stable VM ownership between operations. An uncertain stop keeps its owner.
package enum RuntimeLifecycle: String, CaseIterable, Sendable {
    case empty, running, blocked

    package enum Input: String, CaseIterable, Sendable {
        case launch, execute, stop, exit, stale
    }

    package enum Effect: String, CaseIterable, Sendable { case launch, stop }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.empty, .launch): .perform(.launch)
        case (.running, .execute): .allow
        case (.running, .stop), (.running, .exit), (.blocked, .stop): .perform(.stop)
        case (_, .stale), (.empty, _), (.blocked, _), (.running, .launch): .reject
        }
    }
}
