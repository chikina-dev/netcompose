/// A lease may outlive a VM. Only the current VM can publish or detach its NIC.
package enum AttachmentLifecycle: String, CaseIterable, Sendable {
    case detached, attached, active

    package enum Input: String, CaseIterable, Sendable {
        case attach, activate, detach, release, stale
    }
    package enum Effect: String, CaseIterable, Sendable { case bind, publish, unbind }
    package enum Decision: Equatable {
        case allow, reject
        case perform(Effect)
    }

    package func decide(_ input: Input) -> Decision {
        switch (self, input) {
        case (.detached, .attach): .perform(.bind)
        case (.attached, .activate): .perform(.publish)
        case (.attached, .detach), (.active, .detach): .perform(.unbind)
        case (.attached, .attach), (.active, .attach), (.active, .activate), (.detached, .release): .allow
        case (_, .stale), (.detached, _), (_, .release): .reject
        }
    }
}
