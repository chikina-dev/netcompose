/// Only the durable facts survive a daemon restart. A deadline is never
/// evidence that the previous exit has been consumed.
package enum RestartLifecycle: String, CaseIterable, Sendable {
    case fresh, exited, dispatched, cancelled

    package enum Input: String, CaseIterable, Sendable {
        case exit, dispatch, replace, cancel, stale
    }

    package enum Effect: String, CaseIterable, Sendable {
        case recordExit, consumeExit, replaceAttempt, invalidate
    }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.cancelled, .cancel): .allow
        case (_, .cancel): .perform(.invalidate)
        case (.fresh, .exit), (.dispatched, .exit): .perform(.recordExit)
        case (.exited, .dispatch): .perform(.consumeExit)
        case (.dispatched, .replace): .perform(.replaceAttempt)
        case (_, .stale), (.cancelled, _), (.fresh, _), (.exited, _), (.dispatched, .dispatch): .reject
        }
    }
}
