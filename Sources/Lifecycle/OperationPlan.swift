import Domain
import Foundation
import NetworkAPI

package protocol LifecycleClock: Clock where Instant == ContinuousClock.Instant {
    var wallNow: Date { get }
    func wallDeadline(after delay: Duration) -> Date
}

extension LifecycleClock {
    package var wallNow: Date { Date() }

    package func wallDeadline(after delay: Duration) -> Date {
        let (seconds, attoseconds) = delay.components
        return wallNow.addingTimeInterval(Double(seconds) + Double(attoseconds) / 1e18)
    }
}

extension ContinuousClock: LifecycleClock {}

struct ExitSnapshot: Sendable {
    let code: Int32?
    let retries: Int
    let retryAt: ContinuousClock.Instant?
    var backoff = RestartBackoff()
}


/// A planned reuse names one publication. Decoding this value cannot
/// grant permission to keep a guest.
package struct PublishedGeneration: Equatable, Codable, Sendable {
    package let container: ContainerID
    package let attempt: UUID
    package let publication: TransactionID

    init(_ live: LiveGeneration, publication: TransactionID) {
        container = live.generation.container
        attempt = live.generation.attempt
        self.publication = publication
    }
}


/// One observation per controller. No runtime handles cross into the planner.
package struct Observation: Sendable {
    package let owner: Owner
    package let state: State
    package let prior: Record?
    let exit: ExitSnapshot?
    package var saved: BootConfig? { prior?.boot }
    let published: PublishedGeneration?
    package let hasGuest: Bool
    package let links: [Link]?
    package let removing: Bool

    package func validateStorage(for action: Action) throws {
        guard action != .down && action != .stop else { return }

        if prior?.pendingCreation == true {
            throw Problem(
                "Interrupted creation of \(owner.service). Use down to discard its incomplete disk."
            )
        }
        if removing {
            throw Problem("Removal of \(owner.service) is unfinished. Retry down.")
        }
    }

    package func validateReuse(_ desired: Spec, resolved: BootConfig? = nil) throws {
        guard let saved else { return }
        let fields = desired.differences(from: saved.spec)
        let imageChanged = resolved.map { !saved.canReuse($0) } ?? false
        guard !fields.isEmpty || imageChanged else { return }

        let reason = fields.isEmpty ? "image digest or defaults" : fields.joined(separator: ", ")
        throw Problem(
            "Configuration changed (\(owner.service): \(reason)). Use down then up to recreate. down deletes writable layers."
        )
    }
}


/// A restart is admitted as a restart. Its stop can be scheduled earlier than
/// its start without recording a user request to stay stopped.
package struct Change: Sendable {
    package let owner: Owner
    package let action: Action

    package let steps: [Step]
    let preserving: PublishedGeneration?
    package let stopBeforeStart: Bool
    package let reconcile: Bool

    package let prior: Record?
    let exit: ExitSnapshot?
    package private(set) var boot: BootConfig?
    package let imageSource: Spec?
    package let reservation: [Attachment]?

    package init(
        _ action: Action,
        current: Observation,
        resolved: BootConfig? = nil,
        imageSource: Spec? = nil
    ) throws {
        let original = Lifecycle.plan(current.state, action)
        let recovering = original == .reconcile
        let afterRecovery: State = current.saved == nil ? .absent : .stopped
        let plan = recovering ? Lifecycle.plan(afterRecovery, action) : original

        guard case .perform(let steps) = plan, action != .exec else {
            throw Problem("Cannot \(action) \(current.owner.service) while \(current.state)")
        }
        try current.validateStorage(for: action)
        let boot = resolved ?? current.saved
        self.imageSource = imageSource
        if let imageSource {
            guard action == .up, resolved == nil else { throw Problem("Unexpected image declaration") }
            try current.validateReuse(imageSource)
        } else if action == .up {
            guard let resolved else { throw Problem("Missing configuration: \(current.owner.service)") }
            try current.validateReuse(resolved.spec, resolved: resolved)
        }

        if steps.isEmpty && (action == .start || action == .up) {
            guard let published = current.published, published.container == current.prior?.id else {
                throw Problem("No running generation to preserve: \(current.owner.service)")
            }
            preserving = published
        } else {
            preserving = nil
        }

        self.owner = current.owner
        self.action = action

        stopBeforeStart = action == .restart && steps.first == .stop
        self.steps = stopBeforeStart ? Array(steps.dropFirst()) : steps
        self.reconcile = recovering

        self.prior = current.prior
        self.exit = current.exit
        self.boot = imageSource == nil ? boot : nil
        self.reservation =
            steps.contains(.start) && current.links == nil ? (imageSource ?? boot?.spec)?.networks : nil
    }

    package func binding(_ image: BootConfig) throws -> Self {
        guard imageSource == image.spec, boot == nil, action == .up else {
            throw Problem("Unexpected image result: \(owner.service)")
        }
        if let prior, !prior.boot.canReuse(image) {
            throw Problem(
                "Configuration changed (\(owner.service): image digest or defaults). Use down then up to recreate. down deletes writable layers."
            )
        }
        var change = self
        change.boot = image
        return change
    }
}
