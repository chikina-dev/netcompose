import CaseKinds
import Domain
import Foundation

package struct PendingDiskRemoval: Error, CustomStringConvertible, Sendable {
    package let id: ContainerID
    package let reason: String

    package init(id: ContainerID, reason: String) {
        self.id = id
        self.reason = reason
    }

    package var description: String { "Retired disk \(id): \(reason)" }
}


/// Only the disk owner can turn a verified demand into a destructive write.
/// These values never cross an await or survive the controller's mutation slot.
package struct DiskRemovalPermit: ~Copyable {
    package let record: Record
    fileprivate init(_ record: Record) { self.record = record }
}

package struct LogCapture: ~Copyable {
    package let record: Record
    package let transaction: TransactionID
    fileprivate init(_ record: Record, transaction: TransactionID) {
        self.record = record
        self.transaction = transaction
    }
}

package struct LogRollback: ~Copyable {
    package let id: ContainerID
    fileprivate init(_ id: ContainerID) { self.id = id }
}


package enum StorageLifecycle {
    @CaseKind
    package enum Progress: Sendable {
        case removed
        case retired(PendingDiskRemoval)

        func verifyRemoval() throws {
            switch self {
            case .removed: return
            case .retired(let pending): throw pending
            }
        }
    }

    fileprivate static func remove(_ record: Record, from files: any DiskStore) throws -> Progress {
        do {
            try files.remove(DiskRemovalPermit(record))
            return .removed
        } catch let pending as PendingDiskRemoval where pending.id == record.id {
            return .retired(pending)
        }
    }

    package static let retryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]
}


/// Only the durable deletion decision can retire a live registry entry.
/// Physical cleanup uses the old key even if the service name is reused.
package struct CommittedRemoval: Sendable {
    package let transaction: TransactionID
    private let project: String
    private let id: ProjectID
    private let targets: [String: ContainerID]

    package init(_ transaction: TransactionID, in storage: any ProjectJournal) throws {
        (id, targets) = try storage.committedRemoval(transaction)
        self.transaction = transaction
        project = storage.project
    }

    package func keys(for members: [Owner: ContainerID]) throws -> [RetiredDiskKey] {
        guard members.count == targets.count else { throw Problem("Incomplete retirement group") }
        return try members.map { try key(for: $0.key, matching: $0.value) }
    }

    func key(for owner: Owner, matching target: ContainerID) throws -> RetiredDiskKey {
        guard owner.project == project, targets[owner.service] == target else {
            throw Problem("Unconfirmed retirement: \(owner.service)")
        }
        return RetiredDiskKey(owner: owner, project: id, id: target, operation: transaction)
    }
}


enum DiskDemand: Sendable {
    case verify(ContainerID)
    case create(any DiskStore, BootConfig, any DiskUnpacker, TransactionID)
    case checkpoint(any DiskStore, Record)
}

enum DiskReceipt: ~Copyable, Sendable {
    case verified(ContainerID)
    case created(PreparedDisk)
    case checkpointed(ContainerID)
}

@Receipt
package struct DiskObservation: Sendable {
    package let owner: Owner
    package let id: ContainerID
    package let transaction: TransactionID
    package let result: Result
}

extension DiskObservation {
    package enum Result: Sendable {
        case materialized, verified
        case checkpointed(UUID)
    }

    var declaration: DiskDeclaration {
        switch result {
        case .materialized: .materialize
        case .verified: .verify
        case .checkpointed: .checkpoint
        }
    }
}

enum DiskRepair: Sendable {
    case logs(ContainerID, any DiskStore)
    case retire(Record, any DiskStore)
}

package enum DiskResource {
    /// A prior withdrawal or retirement owns the repair. The caller can
    /// select a disk, but cannot select an effect or provide its evidence.
    package static func reconcile(_ id: ContainerID, on member: Controller) async throws {
        try await Controller.withMutations([member]) { slots in
            let permit = try slots.permit(for: member)
            guard let repair = try await member.diskRepair(for: id, using: permit) else { return }
            let progress: StorageLifecycle.Progress?
            switch repair {
            case .logs(let id, let store):
                try store.restoreLogs(LogRollback(id))
                progress = nil
            case .retire(let record, let store):
                progress = try StorageLifecycle.remove(record, from: store)
            }
            try await member.confirmDiskRepair(id, progress: progress, using: permit)
        }
    }

    package static func materialize(
        _ target: CandidateMember,
        transaction: TransactionID,
        work: Work
    ) async throws {
        try work.command?.check()
        let (store, boot, unpacker) = try await work.controller.stagingInput(
            target,
            transaction: transaction,
            using: work.permit
        )
        try await store.materialize(boot, transaction: transaction, using: unpacker)
    }

    package static func discardStage(
        _ target: CandidateMember,
        transaction: TransactionID,
        work: Work
    ) async throws {
        try await work.controller.discardStaging(target, transaction: transaction, using: work.permit)
    }

    static func withdraw(_ transaction: TransactionID, from member: Controller) async throws {
        try await Controller.withMutations([member]) { slots in
            try await withdraw(transaction, from: member, using: slots.permit(for: member))
        }
    }

    private static func withdraw(
        _ transaction: TransactionID,
        from member: isolated Controller,
        using permit: MutationPermit
    ) throws {
        try member.journal.checkWithdrawal(transaction, owner: member.owner)
        let (demand, files) = try member.withdrawalStorage(transaction, permit: permit)
        do {
            var progress: StorageLifecycle.Progress?
            switch demand {
            case .unchanged, .preparing:
                if member.record == nil { try files.discardStage(nil, transaction: transaction) }
            case .checkpointed(let id): try files.restoreLogs(LogRollback(id))
            case .created(let id):
                guard let record = member.record, record.id == id else {
                    throw Problem("Creation owner changed")
                }
                progress = try StorageLifecycle.remove(record, from: files)
            }
            try member.acceptWithdrawalDisk(transaction, progress: progress, permit: permit)
        } catch {
            try member.rejectWithdrawalDisk(error, permit: permit)
            throw error
        }
    }

    static func readyDirectory(
        for record: Record,
        in storage: any DiskStore,
        clock: any LifecycleClock,
        deadline: ContinuousClock.Instant?
    ) async throws -> URL {
        let limit = deadline ?? clock.now + .seconds(30)
        while true {
            try Task.checkCancellation()
            if let directory = try storage.availableDirectory(for: record) { return directory }
            let now = clock.now
            guard now < limit else { throw Problem("Disk still in use: \(record.service)") }
            try await clock.sleep(until: min(limit, now + .milliseconds(50)), tolerance: nil)
        }
    }


    @discardableResult
    package static func apply(
        _ demand: DiskDeclaration,
        to item: Work,
        transaction: TransactionID,
        gate: LaunchPublication
    ) async throws -> DiskObservation {
        guard gate.transaction == transaction else { throw Problem("Stale disk request") }
        do {
            let request = try await item.controller.requestDisk(demand, work: item, transaction: transaction)
            let receipt: DiskReceipt
            let target: ContainerID
            let result: DiskObservation.Result
            switch request {
            case .verify(let id):
                target = id
                result = .verified
                receipt = .verified(id)
            case .create(let files, let boot, let unpacker, let id):
                let prepared = try await files.prepareDisk(boot, transaction: id, using: unpacker)
                target = prepared.id
                result = .materialized
                receipt = .created(prepared)
            case .checkpoint(let files, let record):
                target = record.id
                let capture = LogCapture(record, transaction: transaction)
                result = .checkpointed(try files.checkpointLogs(capture))
                receipt = .checkpointed(record.id)
            }
            try await item.controller.acceptDisk(receipt, for: transaction, using: item.permit)
            return DiskObservation(
                owner: item.controller.owner,
                id: target,
                transaction: transaction,
                result: result
            )
        } catch {
            try await item.controller.rejectMember(error, publication: gate, using: item.permit)
            throw error
        }
    }
}


extension DiskResource {
    /// The disk owner can wait without keeping the VM's mutation slot. This
    /// observation is a wakeup only. Dispatch probes the writer again.
    static func observeWriter(
        for request: Controller.VMDeclaration,
        on member: Controller
    ) async throws
        -> ContainerID
    {
        let storage = try await Controller.withMutations([member]) { slots in
            try await member.launchDisk(request, using: slots.permit(for: member))
        }
        _ = try await readyDirectory(
            for: request.record,
            in: storage,
            clock: member.clock,
            deadline: request.command?.deadline
        )
        return request.record.id
    }
}
