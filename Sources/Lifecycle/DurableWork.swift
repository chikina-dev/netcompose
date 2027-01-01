import Domain
import Foundation
import NetworkAPI

package struct ImageRemovalInventory: Sendable {
    package var projects = [String: Set<ImageUse>]()
    package var issues = [String: Problem]()

    package init() {}
}

/// A missing parent cannot make an exit or a log checkpoint disappear.
/// Only a verified join supplies a service name for the original disk.
package struct ContainerHandoff: Sendable {
    package enum Kind: Sendable { case logs, exit }
    package let kind: Kind
    package let key: String
    package let owner: Owner?
    package let verified: Bool

    package init(_ kind: Kind, key: String, owner: Owner?, verified: Bool) {
        self.verified = verified
        self.kind = kind
        self.key = key
        self.owner = owner
    }
}

extension HomeInspection {
    package func unfinishedProjects() throws -> Set<String> {
        try unfinishedDeclarations().union(containerHandoffs().compactMap { $0.owner?.project })
    }
}

/// An inventory carries observations only. Dispatch always rechecks the
/// current owner in the journal. Failure of one source cannot erase another.
package struct DurableWork: Sendable {
    package let operations: OperationInventory
    package let projects: Set<String>
    package let unfinished: Set<String>
    package let owners: DurableOwners
    package let network: NetworkCleanupInventory
    package let notices: AcknowledgementInventory
    package let shutdown: ShutdownTarget?

    package let stages: [ContainerID: TransactionID]
    package let retired: [PendingRetirement]
    package let unindexed: [String: Problem]?
    package let images: ImageRemovalInventory
    package let handoffs: [ContainerHandoff]
    package let unknown: [String: Problem]

    fileprivate init(in store: any LifecycleStorage) {
        var missing = [String: Problem]()
        func observe<T>(_ source: String, _ read: () throws -> T) -> T? {
            do { return try read() } catch {
                missing[source] = Problem("Cannot inspect \(source): \(error)")
                return nil
            }
        }

        operations = observe("requests", store.operationInventory) ?? OperationInventory()
        projects = observe("projects") { try Set(store.projects()) } ?? []
        handoffs = observe("container handoffs", store.containerHandoffs) ?? []
        let declarations = observe("project work", store.unfinishedDeclarations) ?? []
        unfinished = declarations.union(handoffs.compactMap { $0.owner?.project })
        owners = observe("ownership", store.durableOwners) ?? DurableOwners()
        network = observe("network cleanup", store.networkCleanup) ?? NetworkCleanupInventory()
        notices =
            observe("network receipts") {
                try store.files(project: "network", service: "receipts").acknowledgementInventory()
            } ?? AcknowledgementInventory()
        shutdown = observe("shutdown", store.pendingShutdown) ?? nil

        stages = observe("staging", store.disks.staging) ?? [:]
        retired = observe("retired disks", store.retirements) ?? []
        unindexed = observe("unindexed storage", store.unindexedStorage)
        images = observe("image removals", store.imageRemovalInventory) ?? ImageRemovalInventory()
        unknown = missing
    }

    package var isolation: [String: Problem] {
        (unindexed ?? [:]).merging(network.issues) { old, _ in old }
            .merging(owners.issues) { old, _ in old }
    }

    package var projectNames: Set<String> {
        projects.union(unfinished).union(owners.projects.keys).union(owners.transactions.keys)
            .union(network.declarations.keys).union(network.allocations.map { $0.owner.project })
    }

    package enum Coverage {
        case complete
        case partial([String: Problem])
    }

    package var coverage: Coverage { unknown.isEmpty ? .complete : .partial(unknown) }

    package var hasPendingWork: Bool {
        guard case .complete = coverage else { return true }
        return shutdown != nil || hasResourceWork
    }

    func verifiedProjects() throws -> Set<String> {
        if case .partial(let missing) = coverage {
            throw Problem("Unverified inventory: " + missing.keys.sorted().joined(separator: ", "))
        }
        return projects
    }

    /// A shutdown handoff may itself be the only remaining work.
    package var hasResourceWork: Bool { hasWorkBeyondNotices || !notices.pending.isEmpty }

    /// An acknowledgement is owned by an already settled transaction.
    /// Only its notification can remain when there are no other owners.
    package var finalNotices: Set<PendingAcknowledgement>? {
        guard projects.isEmpty, !hasWorkBeyondNotices else { return nil }
        return Set(notices.pending)
    }

    private var hasWorkBeyondNotices: Bool {
        !unknown.isEmpty || !operations.isEmpty || !unfinished.isEmpty
            || !owners.issues.isEmpty || !owners.transactions.isEmpty
            || hasNetworkWork || hasStorageWork
    }

    private var hasNetworkWork: Bool {
        !network.declarations.isEmpty || !network.allocations.isEmpty || !network.returns.isEmpty
            || !network.unverified.isEmpty || !network.issues.isEmpty || !network.retries.isEmpty
            || !notices.issues.isEmpty
    }

    private var hasStorageWork: Bool {
        !stages.isEmpty || !retired.isEmpty || unindexed?.isEmpty != true
            || !images.projects.isEmpty || !images.issues.isEmpty || !handoffs.isEmpty
    }
}

extension LifecycleStorage {
    package func durableWork() -> DurableWork { DurableWork(in: self) }
}
