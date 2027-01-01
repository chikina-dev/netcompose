import Domain
import Foundation
import NetworkAPI

/// Composition transfers the store and the inventory it inspected as a pair.
/// Neither handle is exposed to request handlers.
package struct PreparedHome: Sendable {
    private let store: any LifecycleStorage
    private let inventory: StartupProjects
    private let decisionSession = UUID()
    private let inherited: Result<[String: ColdDecisions], Error>
}

@_spi(Persistence) extension PreparedHome {
    package init(
        storage: any LifecycleStorage,
        projects: StartupProjects,
        inherit: () throws -> [String: ColdDecisions]
    ) {
        // A retained copy must never classify a later command as inherited.
        inherited = Result(catching: inherit)
        store = storage
        inventory = projects
    }
}

@_spi(Orchestration) extension PreparedHome {
    package var startupDecisions: Result<[String: ColdDecisions], Error> { inherited }
    package var storage: any LifecycleStorage { store }
    package var projects: StartupProjects { inventory }
}

@_spi(DaemonHost) extension PreparedHome {
    package var decisions: DecisionIntake { DecisionIntake(store: store, session: decisionSession) }
    package var decisionDelivery: DecisionDelivery {
        DecisionDelivery(store: store, session: decisionSession)
    }
}

package typealias DiscoveredProject = Result<[any ManagedStorage], Error>
package typealias StartupProjects = [String: DiscoveredProject]

package enum RestrictedProject: Error {
    case isolated(any RestrictedInventory)
    case awaitingDecision(files: [any ManagedStorage], blocked: Set<String>)
}

package protocol RestrictedInventory: Sendable {
    var projectID: ProjectID { get }
    var permitted: [String: ContainerID] { get }
    var available: [any ManagedStorage] { get }
    var blocked: Set<String> { get }
}


extension RestrictedInventory {
    package func validate(_ operations: [any ProjectOperation]) throws {
        for operation in operations {
            guard let targets = operation.localTargets, !targets.isEmpty,
                targets.allSatisfy({ permitted[$0.key] == $0.value })
            else { throw Problem("Operation crosses an isolated service") }
        }
    }
}


/// Read membership and outstanding decisions in one storage transaction.
package struct AdmissionSnapshot: Sendable {
    package let membership: ProjectMembership?
    package let revisions: [String: UInt64]
    private let operations: [any ProjectOperation]
    private let withdrawing: Set<TransactionID>

    package init(
        membership: ProjectMembership?,
        operations: [any ProjectOperation],
        revisions: [String: UInt64] = [:],
        withdrawing: Set<TransactionID> = []
    ) {
        self.revisions = revisions
        self.membership = membership
        self.operations = operations
        self.withdrawing = withdrawing
    }

    /// Read the decision and the withdrawal marker from the same transaction.
    private func phase(of operation: any ProjectOperation) -> CandidateSnapshot.Decision {
        if operation.committed { return .committed }
        return withdrawing.contains(operation.change.id) ? .withdrawing : .open
    }

    package var phases: [TransactionID: CandidateSnapshot.Decision] {
        operations.reduce(into: [:]) { $0[$1.change.id] = phase(of: $1) }
    }

    package struct Decision: Hashable, Sendable {
        let transaction: TransactionID
        let committed: Bool
    }

    package func decisionsToReview(inherited: ColdDecisions?, activeRequests: Set<UUID>) -> Set<TransactionID>
    {
        Set(
            operations.compactMap { operation in
                // A withdrawal is final even if handing it to the abort
                // journal failed. Open proposals still belong to their writer.
                let id = operation.change.id
                let abandoned = operation.needsOwnerReview(activeRequests: activeRequests)
                guard
                    phase(of: operation) != .open || inherited?.contains(id) == true
                        || abandoned
                else { return nil }
                return id
            }
        )
    }

    package func decisions(affecting services: Set<String>) -> Set<Decision> {
        Set(
            operations.compactMap { operation in
                if !services.isEmpty && operation.permits(services) { return nil }
                return Decision(transaction: operation.change.id, committed: operation.committed)
            }
        )
    }
}


package protocol ProjectLookup: Sendable {
    func admissionSnapshot(project: String) throws -> AdmissionSnapshot
    func stopSnapshot(project: String) throws -> AdmissionSnapshot
    func membership(project: String) throws -> ProjectMembership?
    func inspect(project: String, service: String) throws -> Storage
}

extension ProjectLookup {
    package func stopSnapshot(project: String) throws -> AdmissionSnapshot {
        try admissionSnapshot(project: project)
    }
}

package protocol HomeInspection: ProjectLookup {
    func durableOwners() throws -> DurableOwners
    func projects() throws -> [String]
    func unindexedStorage() throws -> [String: Problem]
    func containerHandoffs() throws -> [ContainerHandoff]
    func unfinishedDeclarations() throws -> Set<String>
    func imageRemovalInventory() throws -> ImageRemovalInventory
    func networkCleanup() throws -> NetworkCleanupInventory
    func dispatchedServices(project: String) throws -> [String]
    func pendingShutdown() throws -> ShutdownTarget?
    func projectReport(_ project: String) throws -> any ProjectReport
    func serviceReports(_ project: String) throws -> [any ServiceReport]
    func protectedSubnets(project: String) throws -> Set<String>
    func savedImages() throws -> Set<String>
}

/// Discovery witnesses may be incomplete or contradictory. None of these
/// identities grants permission to act without a fresh ownership check.
package struct DurableOwners: Sendable {
    package var projects = [String: Set<ProjectID>]()
    package var transactions = [String: Set<TransactionID>]()
    package var containers = [Owner: Set<ContainerID>]()
    package var issues = [String: Problem]()

    package init() {}
}

/// Only a stop of the assigned generation can suppress a cold launch.
package struct VerifiedStops: Sendable {
    package let project: ProjectID
    package let targets: [String: ContainerID]

    package init(targets: [String: ContainerID], membership: ProjectMembership) throws {
        guard !targets.isEmpty, targets.allSatisfy({ membership[$0.key] == .assigned($0.value) }) else {
            throw Problem("Interrupted stop targets a different owner")
        }
        self.project = membership.id
        self.targets = targets
    }
}


package protocol ProjectReport: Sendable {
    func reservations(validating services: Set<String>?) throws -> NetworkReservations
    func outstandingOperations() throws -> [any ProjectOperation]
    func verifiedStops() throws -> VerifiedStops?
    func outstandingStops() throws -> [String: ContainerID]
    func pendingAbort() throws -> TransactionID?
    func pendingRelease() throws -> SubnetRelease?
    func cleanupExhausted(_ id: TransactionID) throws -> Bool
    func ownsRemoteAbort(_ id: TransactionID) throws -> Bool
}

package protocol ServiceReport: Sendable {
    var service: String { get }
    func inspect() throws -> Storage
    func allocationRecoveryExhausted(_ id: ContainerID) throws -> Bool
}


package protocol LifecycleStorage: HomeInspection, OperationJournal {
    func pendingDecisionRetry(_ command: any CommandInput) throws -> DecisionRetry?
    func admitWithdrawal(_ withdrawal: WithdrawalAdmission) throws
    func pendingWithdrawal(_ decision: DecisionRetry) throws -> RemoteAbort
    var disks: any DiskReclamation { get }
    func files(project: String, service: String) throws -> any ManagedStorage
    func existing(project: String) throws -> [any ManagedStorage]
    func resumeMigration(project: String) throws
    func discover(project: String) throws -> [any ManagedStorage]
    func partition(project: String, excluding blocked: Set<String>) throws -> (any RestrictedInventory)?
    func repair(project: String, services: Set<String>) throws -> Set<String>
    func requireIndexedStorage(project: String) throws
    func admitVacantSelection(_ request: OperationRequest) throws
    func clearReservations(project: String, expected: ProjectID?) throws

    func beginShutdownRecovery(for expected: ShutdownTarget) throws -> ShutdownTarget?
    func includingRetirements(since target: ShutdownTarget) throws -> ShutdownTarget
    func complete(_ proof: consuming ShutdownCompletion) throws

    func imageRemovals(project: String) throws -> any ImageRemovals
}

package protocol DeclarationJournal: Sendable {
    var project: String { get }
    func pendingRelease() throws -> SubnetRelease?
    func reserveRelease(_ release: SubnetRelease, under admission: NetworkDispatch) throws
    func finishRelease(_ proof: ReleaseCompletion) throws
}

package protocol ManagedStorage: ContainerStorage, ProjectReport, ServiceReport, DeclarationJournal {
    func projectIdentity() throws -> ProjectID?
    func restoreDefinition(
        members: [String: ContainerID],
        services: [String: Spec],
        reservations: NetworkReservations
    ) throws -> NetworkDefinition?

    func transferInterruptedRemoval(matching target: ContainerID) throws -> RetiredDiskKey?
    func decisionDelay(for id: TransactionID, clock: any LifecycleClock) throws -> Duration?
    func releaseDelay(for release: SubnetRelease, clock: any LifecycleClock) throws -> Duration?
}

/// A candidate without a client receipt is owned by the queue entry for
/// the transaction itself, including the period before a VM is enrolled.
package enum CandidateOrigin: Sendable {
    case request(UUID)
    case queue
    case untracked
}

extension ProjectOperation {
    package func independentTargets(among operations: [any ProjectOperation]) -> [String: ContainerID]? {
        guard !change.needsNetwork, let localTargets, !localTargets.isEmpty else { return nil }
        let names = Set(localTargets.keys)
        guard operations.allSatisfy({ $0.change.id == change.id || $0.permits(names) }) else { return nil }
        return localTargets
    }

    package func needsOwnerReview(activeRequests: Set<UUID>) -> Bool {
        switch origin {
        case .request(let id): !activeRequests.contains(id)
        case .queue: true
        case .untracked: false
        }
    }
}

package protocol ProjectOperation: Sendable {
    var origin: CandidateOrigin { get }
    var requestID: UUID? { get }
    var localTargets: [String: ContainerID]? { get }
    var creating: [String: ContainerID]? { get }
    var change: NetworkChange { get }
    var committed: Bool { get }
    var canRetryConfirmation: Bool { get }
    var foreground: [String: ContainerID]? { get }
    func permits(_ services: Set<String>) -> Bool
    func resolution(in network: NetworkSnapshot?) throws -> RecoveryPlanner.ProjectDecision
}


/// The namespace is reusable. A reclamation request always names the
/// original project, disk and deletion, including after a cold start.
package struct RetiredDiskKey: Hashable, Sendable {
    package let owner: Owner
    package let project: ProjectID
    package let id: ContainerID
    package let operation: TransactionID

    package init(owner: Owner, project: ProjectID, id: ContainerID, operation: TransactionID) {
        self.owner = owner
        self.project = project
        self.id = id
        self.operation = operation
    }
}

package struct PendingRetirement: Sendable {
    package let key: RetiredDiskKey
    package let description: String
    package let retryDelay: Duration?
    package let retryAt: Date?

    package var project: String { key.owner.project }
    package var service: String { key.owner.service }
    package var id: ContainerID { key.id }
    package var operation: TransactionID { key.operation }
    package var canRetry: Bool { retryDelay != nil }

    package init(key: RetiredDiskKey, description: String, retryDelay: Duration?, retryAt: Date? = nil) {
        self.key = key
        self.description = description
        self.retryDelay = retryDelay
        self.retryAt = retryAt
    }
}

package protocol DiskReclamation: Sendable {
    func staging() throws -> [ContainerID: TransactionID]
    func discardStage(_ id: ContainerID, operation: TransactionID) throws
    func inventoryForCleanup() throws -> [PendingRetirement]
    func reclaim(_ key: RetiredDiskKey, under permit: DiskReclamationPermit) throws
}

extension LifecycleStorage {
    package func retirements() throws -> [PendingRetirement] { try disks.inventoryForCleanup() }
}
