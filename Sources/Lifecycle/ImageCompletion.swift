import Domain
import Foundation

package protocol ImageRemovalCatalog: Sendable {
    func remove(_ permission: consuming ImageRemovalPermit) async throws -> [String]
}

/// Only the owner of an admitted down can bind a removal to its live
/// references. A catalog client cannot substitute an empty protection set.
package struct ImageRemovalPermit: ~Copyable, Sendable {
    package let targets: Set<ImageUse>
    package let protected: Set<String>

    fileprivate init(_ removal: borrowing PendingImageRemoval, protected: Set<String>) {
        targets = removal.targets
        self.protected = protected
    }
}

package protocol ImageRemovals: Sendable {
    func authorized(by admission: borrowing ImageRemovalAdmission) throws -> PendingImageRemoval
}

package struct ImageRemovalAdmission: ~Copyable, Sendable {
    package let request: OperationRequest

    fileprivate init(_ request: OperationRequest) { self.request = request }
}

package struct ImageRemovalConfirmation: ~Copyable, Sendable {
    package let request: UUID
    package let project: String
    package let selected: [String]
    package let mode: RemoveImages
    package let targets: [ImageUse]

    fileprivate init(_ spec: OperationRequest, removed: Set<ImageUse>) throws {
        guard case .down(let names, let removal) = spec.command,
            let expected = spec.removalTargets, Set(expected) == removed
        else { throw Problem("Unverified image removal") }
        request = spec.id
        project = spec.project
        selected = names
        mode = removal
        targets = expected
    }
}

package struct PendingImageRemoval: ~Copyable, Sendable {
    fileprivate let targets: Set<ImageUse>
    fileprivate let acknowledge: @Sendable (borrowing ImageRemovalConfirmation) throws -> Void

    package init(
        targets: Set<ImageUse>,
        acknowledge: @escaping @Sendable (borrowing ImageRemovalConfirmation) throws -> Void
    ) {
        self.targets = targets
        self.acknowledge = acknowledge
    }
}


/// Only the composition root binds the physical catalog, home and
/// publication scope. Jobs cannot supply their own storage or catalog.
package struct ImageDelivery: Sendable {
    fileprivate let store: any LifecycleStorage
    fileprivate let catalog: any ImageRemovalCatalog
    fileprivate let launches: LaunchScope

    package func completion(for request: UUID, issuer: RemovalIssuer) -> ImageCompletion {
        ImageCompletion(delivery: self, request: request, issuer: issuer)
    }
}

@_spi(DaemonHost) extension ImageDelivery {
    package init(home: PreparedHome, catalog: any ImageRemovalCatalog, launches: LaunchScope) {
        self.init(store: home.storage, catalog: catalog, launches: launches)
    }
}

package struct ImageCompletion: Sendable {
    fileprivate let delivery: ImageDelivery
    fileprivate let request: UUID
    fileprivate let issuer: RemovalIssuer

    package func remove(for id: UUID) async throws -> [String] {
        let store = delivery.store
        guard id == request, let spec = try store.pendingRequest(id), case .down = spec.command else {
            throw Problem("Missing image removal request")
        }
        try issuer.checkImages(for: spec)
        let journal = try store.imageRemovals(project: spec.project)
        let removal = try journal.authorized(by: ImageRemovalAdmission(spec))

        // A project restriction needs its own recovery. Physical ownership
        // is re-read with the saved image references at delivery time.
        let restricted = delivery.launches.isolation.keys.contains { !$0.hasPrefix("@disk/") }
        guard removal.targets.isEmpty || !restricted else {
            throw Problem("Kept images: some project references cannot be verified")
        }
        let protected: Set<String> = try removal.targets.isEmpty ? [] : store.savedImages()

        try issuer.consumeImages(for: spec)
        let report: [String] =
            try await removal.targets.isEmpty
            ? [] : delivery.catalog.remove(ImageRemovalPermit(removal, protected: protected))
        let confirmation = try ImageRemovalConfirmation(spec, removed: removal.targets)
        try removal.acknowledge(confirmation)
        return report
    }
}
