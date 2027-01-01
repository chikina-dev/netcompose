import Domain
import Foundation

public struct SessionHandoff: Codable, Equatable, Sendable {
    package let instance: InstanceID
    package let previous: Generation
    package let operation: UUID

    package init(instance: InstanceID, previous: Generation, operation: UUID = UUID()) {
        self.instance = instance
        self.previous = previous
        self.operation = operation
    }
}


package enum RegistrationScope: Hashable, Codable, Sendable {
    case project(ProjectID)
    case builder
}

public struct RegistrationOrder: Codable, Equatable, Sendable {
    package let session: Generation
    package let number: UInt64

    package init(session: Generation, number: UInt64) {
        self.session = session
        self.number = number
    }
}


/// Identifies an in-flight request across management handoff. No session authority is persisted.
public struct PrepareTarget: Codable, Equatable, Sendable {
    package let transaction: TransactionID
    package let instance: InstanceID
    package let project: String
    package let projectID: ProjectID

    package init?(_ change: NetworkChange) throws {
        guard let peer = change.instance else { return nil }
        guard let id = change.desired?.id else { throw Problem("Missing network project identity") }
        transaction = change.id
        instance = peer
        project = change.project
        projectID = id
    }
}


package enum NetworkDecision: String, Codable, Sendable {
    case commit, abort
}

package struct NetworkReceipt: Codable, Equatable, Sendable {
    package let project: String
    package let projectID: ProjectID?
    package let decision: NetworkDecision

    package init(project: String, projectID: ProjectID?, decision: NetworkDecision) {
        self.project = project
        self.projectID = projectID
        self.decision = decision
    }
}

public struct PendingAcknowledgement: Codable, Hashable, Sendable {
    package let instance: InstanceID
    package let transaction: TransactionID

    package init(instance: InstanceID, transaction: TransactionID) {
        self.instance = instance
        self.transaction = transaction
    }
}
