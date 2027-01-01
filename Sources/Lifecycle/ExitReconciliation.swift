import Domain
import Foundation
import NetworkAPI

/// A wakeup cannot return a successor's allocation. The retained allocation
/// row and saved exit, rather than the delivery, survive daemon replacement.
struct ExitReconciliation: Sendable, Equatable {
    enum Disposition {
        case retained
        case returnAllocation(VMGeneration)
    }

    enum Source: Equatable, Sendable {
        case exit(VMGeneration)
        case unused(ContainerID)
    }
    let source: Source
    let allocation: UUID
    let deadline: ContinuousClock.Instant

    func matches(_ record: Record?, generation: VMGeneration?, lease: Lease?) -> Bool {
        guard allocation == lease?.id, let record else { return false }
        switch source {
        case .exit(let original): return original == generation && original.container == record.id
        case .unused(let target): return target == record.id && record.pendingCreation == true
        }
    }
}
