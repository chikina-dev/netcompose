import Domain
import Foundation
import NetworkAPI

/// The target identity and command sequence are captured before the survey.
/// A plan cannot be rebased onto a later command, even for the same disk.
package struct RestartOperation: Sendable, Equatable, Codable {
    package struct Target: Sendable, Equatable, Codable {
        package let id: ContainerID
        package let revision: UInt64

        package init(id: ContainerID, revision: UInt64) {
            self.id = id
            self.revision = revision
        }
    }

    package let project: ProjectID
    package let targets: [String: Target]

    package init(project: ProjectID, targets: [String: Target]) {
        self.project = project
        self.targets = targets
    }
}

/// An interrupted replacement may be retained only by a separate, durable
/// decision about that exact VM. The withdrawn candidate never publishes it.
package struct RestartAdoption: Sendable {
    package let decision: TransactionID
    package let candidate: TransactionID
    package let owner: Owner
    package let container: ContainerID
    package let attempt: UUID
    package let exited: Bool

    init(_ evidence: ActivationEvidence) throws {
        guard evidence.state == .running || evidence.state == .exited else {
            throw Problem("No observable replacement")
        }
        decision = TransactionID()
        candidate = evidence.publication.transaction
        owner = evidence.owner
        container = evidence.generation.container
        attempt = evidence.generation.attempt
        exited = evidence.state == .exited
    }
}

package protocol RestartIntake: Sendable {
    func adoptReplacement(_ proof: RestartAdoption) throws
    func restartSnapshot(_ targets: [String: ContainerID]) throws -> RestartOperation
    func beginRestarts(_ authorization: consuming RestartRegistration) throws -> [NetworkChange]
}


package struct RestartRegistration: ~Copyable, Sendable {
    package let intents: [ProjectIntent]
    package let expected: RestartOperation
    package let request: OperationRequest?

    fileprivate init(_ intents: [ProjectIntent], expected: RestartOperation, request: OperationRequest?) {
        self.intents = intents
        self.expected = expected
        self.request = request
    }
}

/// Only admission can propose a replacement. The executor sees a committed
/// journal entry and can only consume its original request.
package struct RestartSubmission: ~Copyable, Sendable {
    private let intake: any RestartIntake
    private let expected: RestartOperation
    private let command: (any CommandAuthority)?

    init(_ work: Work, targets: [String: ContainerID]) throws {
        command = work.command
        intake = work.controller.restartIntake
        expected = try intake.restartSnapshot(targets)
    }

    package consuming func acceptServices(_ intents: [ProjectIntent]) throws -> [NetworkChange] {
        guard intents.count == expected.targets.count,
            intents.allSatisfy({ $0.action == .restart && $0.operation == command?.submission?.id })
        else { throw Problem("Mismatched restart submission") }
        if let command {
            return try command.acceptRestart(expected) {
                try intake.beginRestarts(
                    RestartRegistration(intents, expected: expected, request: command.submission)
                )
            }
        }
        return try intake.beginRestarts(RestartRegistration(intents, expected: expected, request: nil))
    }
}


/// The same persisted request is observed before stopping the old guest,
/// before acquiring a lease, and after a process restart.
enum Replacement: Equatable {
    case stopCurrent, launch, superseded, awaitingOutcome

    static func evaluate(
        request: TransactionID,
        demand: RestartIntent?,
        hasGuest: Bool,
        stopping: Bool
    ) -> Self {
        guard !stopping else { return .superseded }
        switch demand {
        case .requested(request): return hasGuest ? .stopCurrent : .launch
        case .dispatched: return .awaitingOutcome
        case .requested, nil: return .superseded
        }
    }
}
