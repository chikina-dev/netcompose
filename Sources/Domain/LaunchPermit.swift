import Foundation

/// A permit is issued during a synchronous state transition. Only the
/// matching completion may promote this particular attempt to running.
package struct LaunchPermit<Phase>: ~Copyable, Sendable {
    package let id: UUID
    fileprivate init(_ id: UUID) { self.id = id }
}

package enum ReadyToLaunch {}
package enum AwaitingGuest {}


extension Lifecycle {
    package static func reserveLaunch(
        from state: inout State,
        id: UUID
    ) throws -> LaunchPermit<ReadyToLaunch> {
        guard let next = reduce(state, .starting) else { throw Problem("Cannot launch from \(state)") }
        state = next
        return LaunchPermit(id)
    }
}

extension LaunchPermit where Phase == ReadyToLaunch {
    package consuming func dispatch() -> LaunchPermit<AwaitingGuest> {
        LaunchPermit<AwaitingGuest>(id)
    }
}

extension LaunchPermit where Phase == AwaitingGuest {
    package consuming func confirm(_ generation: UUID, in state: inout State) throws {
        guard id == generation, let next = Lifecycle.reduce(state, .started) else {
            throw Problem("Unexpected VM completion")
        }
        state = next
    }
}
