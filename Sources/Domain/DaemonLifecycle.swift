/// Request admission is independent of the health of any one project.
package enum DaemonLifecycle: String, CaseIterable, Sendable {
    case starting, serving, draining, stopped

    package enum Input: String, CaseIterable, Sendable {
        case classified, request, shutdown, drained
    }

    package enum Effect: String, CaseIterable, Sendable {
        case open, close, finish
    }

    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.starting, .classified): .perform(.open)
        case (.serving, .request): .allow
        case (.starting, .shutdown), (.serving, .shutdown): .perform(.close)
        case (.draining, .drained): .perform(.finish)
        case (.draining, .shutdown), (.stopped, .shutdown), (.stopped, .drained): .allow
        default: .reject
        }
    }

    @discardableResult
    package mutating func apply(_ input: Input) -> Bool {
        switch decide(input) {
        case .allow: return true
        case .reject: return false
        case .perform(let effect):
            switch effect {
            case .open: self = .serving
            case .close: self = .draining
            case .finish: self = .stopped
            }
            return true
        }
    }
}
