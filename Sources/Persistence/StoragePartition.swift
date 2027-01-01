import Domain
import Foundation
import Lifecycle

/// Observation can restrict cleanup before a decision is settled. Only a
/// verified inventory can authorize restoration or a local transaction.
struct StoragePartition: RestrictedInventory {
    let projectID: ProjectID
    let permitted: [String: ContainerID]
    let available: [any ManagedStorage]
    let blocked: Set<String>

    static func inspect(in home: URL, project: String, excluding failed: Set<String> = []) throws -> Self? {
        let anchor = try ContainerFiles(home: home, project: project, service: "recovery")
        let operations = try anchor.pendingOperations()
        guard operations.allSatisfy({ $0.localTargets != nil }), try anchor.pendingAbort() == nil,
            try anchor.pendingRelease() == nil
        else { return nil }
        guard let partition = try scan(anchor, excluding: failed) else { return nil }
        guard !partition.available.isEmpty else { return nil }
        try partition.validate(operations)
        _ = try anchor.reservations(validating: Set(partition.permitted.keys))
        return partition
    }

    /// Exclusions alone confer no right to detach a guest or launch a VM.
    static func exclusions(beforeDecision anchor: ContainerFiles, failed: Set<String>) throws -> Set<String> {
        try scan(anchor, excluding: failed)?.blocked ?? failed
    }

    private static func scan(_ anchor: ContainerFiles, excluding failed: Set<String>) throws -> Self? {
        let project = anchor.project
        guard let metadata = try anchor.db.read({ try $0.get(anchor.projectKey) }),
            !metadata.retiring, let inventory = metadata.inventory,
            !inventory.containers.isEmpty
        else { return nil }

        let files = try ContainerFiles.existing(in: anchor.home, project: project)
        let known = Set(inventory.containers.keys)
        guard failed.isSubset(of: known) else { throw Problem("Unverified recovery owner") }
        let indexed = Set(files.map(\.service))
        guard Set(inventory.containers.values).count == known.count else {
            throw Problem("Unverified project membership for \(project)")
        }

        // A disk may be staged before membership or awaiting retirement after it.
        // Neither can be admitted as a live member. Storage still owns its cleanup.
        let assigned = Set(inventory.containers.values)
        for file in files where !known.contains(file.service) {
            switch try file.inspect() {
            case .blocked(.unfinished(let record)), .blocked(.retiring(let record)):
                guard !assigned.contains(record.id) else { throw Problem("Duplicate disk owner") }
            default:
                throw Problem("Unverified project membership for \(project)")
            }
        }

        var specs = [String: Spec]()
        var blocked = known.subtracting(indexed).union(failed)
        for file in files where known.contains(file.service) {
            do {
                guard case .available(let record) = try file.inspect(),
                    record.id == inventory.containers[file.service]
                else { return nil }
                specs[file.service] = record.boot.spec
            } catch {
                blocked.insert(file.service)
            }
        }
        guard !blocked.isEmpty else { return nil }

        let definition = ProjectSpec(name: project, services: specs)
        for name in try definition.order(allowMissing: true) {
            if let spec = specs[name], !blocked.isDisjoint(with: spec.dependsOn) {
                blocked.insert(name)
            }
        }
        let eligible = files.filter { specs[$0.service] != nil && !blocked.contains($0.service) }
        return Self(
            projectID: metadata.id,
            permitted: inventory.containers.filter { !blocked.contains($0.key) },
            available: eligible,
            blocked: blocked
        )
    }
}
