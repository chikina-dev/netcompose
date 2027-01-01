import CaseKinds
import Darwin
import Domain
import Foundation
import NetworkAPI
import Synchronization

package struct Record: Equatable, Sendable {
    package let id: ContainerID
    package let service: String
    package let boot: BootConfig
    package var manuallyStopped: Bool
    package var pendingCreation: Bool?

    package init(
        id: ContainerID,
        service: String,
        boot: BootConfig,
        manuallyStopped: Bool,
        pendingCreation: Bool?
    ) {
        self.id = id
        self.service = service
        self.boot = boot
        self.manuallyStopped = manuallyStopped
        self.pendingCreation = pendingCreation
    }
}

/// Only an available disk can be used for a new launch. A blocked record
/// identifies work to reconcile, never permission to open the disk.
@CaseKind
package enum Storage: Sendable {
    case absent
    case available(Record)
    case blocked(StorageIssue)

    package var record: Record? {
        switch self {
        case .absent: nil
        case .available(let record): record
        case .blocked(let issue): issue.record
        }
    }

    var availableRecord: Record? {
        if case .available(let record) = self { return record }
        return nil
    }

    package var removing: Bool {
        if case .blocked(.retiring) = self { return true }
        return false
    }

    package static func indexed(_ record: Record) -> Self {
        record.pendingCreation == true ? .blocked(.unfinished(record)) : .available(record)
    }
}


package enum StorageIssue: Error, Sendable, CustomStringConvertible {
    case unfinished(Record)
    case retiring(Record)
    case unverified(String)

    var record: Record? {
        switch self {
        case .unfinished(let record), .retiring(let record): record
        case .unverified: nil
        }
    }

    package var description: String {
        switch self {
        case .unfinished: "Interrupted creation. Use down to discard."
        case .retiring: "Interrupted deletion. Retry down."
        case .unverified(let reason): reason
        }
    }
}


@CaseKind
package enum RestartIntent: Codable, Sendable, Equatable {
    case requested(TransactionID)
    case dispatched(UUID)
}


/// Only the operation that prepared the disk may start it before publication.
package struct PreparedDisk: ~Copyable, Sendable {
    private let record: Record

    fileprivate init(_ record: Record) throws {
        guard record.pendingCreation == true else { throw Problem("Expected a newly prepared disk") }
        self.record = record
    }

    package var id: ContainerID { record.id }
    package consuming func take() -> Record { record }
}


/// Every consumer checks the descriptor it will actually use, including
/// detached processes and the two streams of a rollback checkpoint.
package enum LogAccess {
    case read, append, checkpoint, restore

    private var flags: Int32 {
        switch self {
        case .read: O_RDONLY
        case .append: O_WRONLY | O_APPEND | O_CREAT
        case .checkpoint: O_WRONLY | O_CREAT
        case .restore: O_WRONLY
        }
    }

    package func open(_ path: URL) throws -> FileHandle {
        let fd = Darwin.open(path.path, flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open log: \(path.lastPathComponent)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = try Self.inspect(handle)
        return handle
    }

    package static func inspect(_ handle: FileHandle) throws -> stat {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_nlink == 1, info.st_uid == geteuid()
        else { throw Problem("Cannot verify log owner") }
        return info
    }
}

public protocol DiskUnpacker: Sendable {
    /// Ownership of the original open descriptor passes to the disk store.
    func unpack(_ config: BootConfig, to disk: DiskDestination) async throws -> FileHandle
}

/// The inode belongs to the candidate as soon as it is opened. Only a
/// successful return from the unpacker can attest to the contents.
public struct DiskDestination: Sendable {
    let path: URL
    private let opened: @Sendable (FileHandle) throws -> Void

    @_spi(Persistence) public init(path: URL, opened: @escaping @Sendable (FileHandle) throws -> Void) {
        self.path = path
        self.opened = opened
    }

    public func create(
        writing write: @Sendable (FileHandle) async throws -> Void
    ) async throws -> FileHandle {
        try Task.checkCancellation()
        let flags = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.open(path.path, flags, 0o600)
        guard fd >= 0 else { throw Problem("Cannot create disk: \(path.lastPathComponent)") }

        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try opened(output)
            try Task.checkCancellation()
            try await write(output)
            try Task.checkCancellation()
            return output
        } catch {
            throw UnconfirmedDiskOutput(file: output, cause: error)
        }
    }
}

/// Keep the open descriptor until the disk store confirms the physical
/// identity. A plain error conveys no ownership of the destination.
package struct UnconfirmedDiskOutput: Error {
    package let file: FileHandle
    package let cause: any Error

    fileprivate init(file: FileHandle, cause: any Error) {
        self.file = file
        self.cause = cause
    }
}

package protocol DiskStore: Sendable {
    func membership() throws -> ProjectMembership?
    func restorationMembership(for record: Record) throws -> ProjectMembership
    var project: String { get }
    var service: String { get }

    func observeStorage() -> Storage
    func directory(for record: Record) throws -> URL
    func availableDirectory(for record: Record) throws -> URL?
    func checkAdmission(stopped: ContainerID?) throws
    func materialize(
        _ boot: BootConfig,
        transaction: TransactionID,
        using unpacker: any DiskUnpacker
    ) async throws
    func discardStage(_ id: ContainerID?, transaction: TransactionID) throws
    func stage(
        _ boot: BootConfig,
        transaction: TransactionID,
        using unpacker: any DiskUnpacker
    ) async throws -> Record
    func remove(_ request: consuming DiskRemovalPermit) throws

    func openLogs() throws -> (FileHandle, FileHandle)
    func checkpointLogs(_ request: consuming LogCapture) throws -> UUID
    func logsPending(_ id: ContainerID) throws -> Bool
    func restoreLogs(_ request: consuming LogRollback) throws
}

extension DiskStore {
    package func prepareDisk(
        _ boot: BootConfig,
        transaction: TransactionID,
        using unpacker: any DiskUnpacker
    ) async throws -> PreparedDisk {
        try await PreparedDisk(stage(boot, transaction: transaction, using: unpacker))
    }

    package func inspect() throws -> Storage {
        let state = observeStorage()
        if case .blocked(.unverified(let reason)) = state { throw Problem(reason) }
        return state
    }
}


/// Members accepted by the same durable write. A later request may own
/// exactly the same container IDs, so confirmation must carry the group too.
public struct SavedStops: Sendable {
    package let group: TransactionID
    package let members: Set<ContainerID>
    fileprivate(set) var returnGrant: StopReturnGrant?
    // An uncommitted creation has a resident VM but no durable stop row.
    fileprivate(set) var admittedVMs = Set<VMGeneration>()

    @_spi(Persistence) public init(group: TransactionID, members: Set<ContainerID>) {
        self.group = group
        self.members = members
    }
}


/// A newly accepted stop can return each member's pending allocation
/// once. Reconstructed groups carry no new dispatch rights.
final class StopReturnGrant: Sendable {
    private let outstanding: Mutex<Set<ContainerID>>
    fileprivate init(_ targets: Set<ContainerID>) { outstanding = Mutex(targets) }
    func consume(_ target: ContainerID) throws {
        guard outstanding.withLock({ $0.remove(target) }) != nil else {
            throw Problem("Stop return already delivered")
        }
    }
}

/// Admission fixes the order before attempting a write. A storage outage
/// transfers this exact order to the VM owner, never the right to mint one.
package struct StopSubmission: ~Copyable, Sendable {
    package let group: TransactionID
    package let targets: [Record]
    package let unavailable: VerifiedStops?
    package let request: OperationRequest?

    package var order: StopOrder {
        .admitted(group, revisions: request?.expectedRevisions ?? [:])
    }

    init(
        _ targets: [Record],
        including unavailable: VerifiedStops?,
        request: OperationRequest?,
        group: TransactionID = TransactionID()
    ) {
        self.group = group
        self.targets = targets
        self.unavailable = unavailable
        self.request = request
    }
}


/// The registration passed to the writer cannot be constructed by an
/// orchestrator. Each active target comes with its source of VM identity.
package struct StopSelection: ~Copyable, Sendable {
    private let group = TransactionID()
    private let project: String?
    private let targets: [Record]
    private let unavailable: VerifiedStops?
    private let request: OperationRequest?
    private var order: StopOrder { .admitted(group, revisions: request?.expectedRevisions ?? [:]) }
    private let scope: LaunchScope
    private let active: [ContainerID: UUID]
    private let generations: Set<VMGeneration>
    private let observations: [VMObservation]
}

@_spi(Orchestration) extension StopSelection {
    package init(
        _ targets: [(Controller, Record)],
        in scope: LaunchScope,
        including unavailable: VerifiedStops?,
        request: OperationRequest?
    ) throws {
        // Reject a selection mismatch before any write can be mistaken
        // for a storage outage. An unavailable snapshot still permits
        // the caller's pinned emergency targets.
        func validateTarget(_ name: String, id: ContainerID) throws {
            guard let request else { return }
            guard request.action == .stop else { throw StopSuperseded() }
            if request.incarnation != nil || !request.targets.isEmpty {
                guard let expected = request.targets[name],
                    expected == id || (expected == nil && request.incarnation == nil)
                else { throw StopSuperseded() }
            }
        }

        if let unavailable {
            for (name, disk) in unavailable.targets {
                try validateTarget(name, id: disk)
                try scope.requireAbsent(disk)
            }
        }
        let project = request?.project ?? targets.first?.0.owner.project
        var observations = [VMObservation]()
        var active = [ContainerID: UUID]()
        var generations = Set<VMGeneration>()
        for (controller, record) in targets {
            try validateTarget(record.service, id: record.id)
            guard controller.owner.project == project, controller.owner.service == record.service,
                active[record.id] == nil
            else { throw StopSuperseded() }
            active[record.id] = controller.identity
            if let vm = try scope.resident(record.id, ownedBy: controller.identity) {
                generations.insert(vm)
            }
            if let resident = controller.availability.resident {
                guard resident.generation.container == record.id else { throw StopSuperseded() }
                observations.append(resident)
            }
        }
        self.scope = scope
        self.project = project
        self.active = active
        self.generations = generations
        self.observations = observations
        self.targets = targets.map(\.1)
        self.unavailable = unavailable
        self.request = request
    }

    package final class Interruption: Sendable {
        package let result: Result<SavedStops, Error>
        private let order: StopOrder
        private let owners: Mutex<[ContainerID: UUID]>
        private let generations: Set<VMGeneration>

        fileprivate init(_ selection: borrowing StopSelection, result: Result<SavedStops, Error>) {
            self.result = result
            order = selection.order
            owners = Mutex(selection.active)
            generations = selection.generations
        }

        func take(_ disk: ContainerID, owner: UUID, resident: VMGeneration?) -> StopOrder? {
            owners.withLock { pending in
                guard pending[disk] == owner else { return nil }
                pending[disk] = nil
                if let resident, !generations.contains(resident) { return nil }
                return order
            }
        }
    }

    /// A stop can interrupt a suspended restart only once the intake
    /// has either persisted this selection or returned its own failure.
    package consuming func interrupt(
        in project: String,
        store: any LifecycleStorage,
        missingSnapshot: Bool
    ) throws -> Interruption {
        guard self.project == nil || self.project == project else { throw StopSuperseded() }
        let result: Result<SavedStops, Error>
        do {
            if missingSnapshot {
                guard try store.membership(project: project) == nil else { throw StopSuperseded() }
                throw Problem("Foreground membership was unavailable at disconnect")
            }
            let anchor = try store.files(project: project, service: "stop")
            result = .success(try register(to: anchor, in: scope))
        } catch let rejection as any StopRejection {
            throw rejection
        } catch {
            guard !active.isEmpty else { throw error }
            result = .failure(try failedAdmission(error))
        }
        return Interruption(self, result: result)
    }

    private func failure(for error: Error) -> StopPersistenceFailure {
        let attempts = Dictionary(uniqueKeysWithValues: generations.map { ($0.container, $0.attempt) })
        var recoveries = [UUID: StopRecovery]()
        for record in targets {
            guard let owner = active[record.id] else { continue }
            recoveries[owner] = StopRecovery(
                order: order,
                record: record,
                attempt: attempts[record.id]
            )
        }
        return StopPersistenceFailure(
            recoveries: recoveries,
            waiting: scope.stopDependencies(among: Set(active.keys)),
            cause: error
        )
    }

    private func closeAccess() {
        scope.closeAccess(to: Set(active.keys), group: group)
        VMObservation.closeAccess(observations)
    }

    private func failedAdmission(_ error: Error) throws -> StopPersistenceFailure {
        if let failure = error as? StopPersistenceFailure { return failure }
        try validateOwners()
        closeAccess()
        return failure(for: error)
    }

    package consuming func submit(to member: Controller) throws -> SavedStops {
        try register(to: member.stopIntake, in: member.launches)
    }

    private func validateOwners() throws {
        if let unavailable {
            for disk in unavailable.targets.values { try scope.requireAbsent(disk) }
        }
        let residents = try active.compactMap { try scope.resident($0.key, ownedBy: $0.value) }
        guard Set(residents) == generations else { throw StopSuperseded() }
    }

    package consuming func submit(to intake: any ManagedStorage, in current: LaunchScope) throws -> SavedStops
    {
        try register(to: intake, in: current)
    }

    private borrowing func register(to intake: any StopIntake, in current: LaunchScope) throws -> SavedStops {
        guard current === scope, project == nil || project == intake.project else { throw StopSuperseded() }
        try validateOwners()
        do {
            let submission = StopSubmission(targets, including: unavailable, request: request, group: group)
            var saved = try intake.acceptStop(submission)
            guard saved.group == group else { throw Problem("Stop registration changed") }
            saved.admittedVMs = generations
            closeAccess()
            if request != nil { saved.returnGrant = StopReturnGrant(saved.members) }
            return saved
        } catch let rejection as any StopRejection {
            throw rejection
        } catch {
            closeAccess()
            throw failure(for: error)
        }
    }
}

package protocol StopIntake: Sendable {
    var project: String { get }
    func acceptStop(_ submission: consuming StopSubmission) throws -> SavedStops
}

package enum StopOrder: Sendable, Equatable {
    case admitted(TransactionID, revisions: [String: UInt64] = [:])
    case removal(TransactionID)

    package var group: TransactionID {
        switch self {
        case .admitted(let id, _), .removal(let id): id
        }
    }
}

/// A failed write carries only the recoveries captured at admission.
/// It cannot acquire a different VM when redelivered.
package struct StopPersistenceFailure: Error, CustomStringConvertible {
    let recoveries: [UUID: StopRecovery]
    let waiting: [String: StopBlockers]
    let cause: any Error
    package var description: String { String(describing: cause) }
}

package struct StopRecovery: Sendable {
    package let order: StopOrder
    package let record: Record
    package let attempt: UUID?
}

/// The controller issues this only inside the prepared removal's mutation slot.
package struct RemovalStopRequest: Sendable {
    package let target: Record
    package let transaction: TransactionID

    init(_ target: Record, transaction: TransactionID) {
        self.target = target
        self.transaction = transaction
    }
}

package protocol StopStore: Sendable {
    func authorizesReturn(_ record: Record, group: TransactionID) throws -> Bool
    func pendingStop(for record: Record) throws -> TransactionID?
    func pendingStopGroup(for record: Record) throws -> SavedStops?
    func resumeStop(_ recovery: StopRecovery) throws -> SavedStops
    func activateRemovalStop(_ request: RemovalStopRequest) throws -> SavedStops
    func observedStop(_ completion: StopCompletion, request: UUID) throws -> Bool
    func confirmStop(_ completion: StopCompletion) throws
}


package enum NonDelivery: Sendable {
    case recorded
    case historyRestored
}

package protocol LaunchStore: Sendable {
    func reserveLaunch(_ claim: LaunchClaim) throws -> RestartHistory?
    func beginDelivery(_ claim: LaunchClaim) throws
    func closeUndelivered(_ claim: LaunchClaim) throws -> NonDelivery
}

/// Reading durable history does not authorize completing it. These values
/// are issued by the live lifecycle owner and never reconstructed by a reader.
package struct RestartSettlement: Sendable {
    package let target: ContainerID
    package let expected: RestartIntent
}

package struct ObservedExit: Sendable {
    package let update: ExitUpdate
}

package protocol RestartStore: LaunchStore {
    func restartIntent(_ id: ContainerID) throws -> RestartIntent?
    func failedBeforeReplacement(_ id: ContainerID) throws -> Bool
    func restartHistory(_ id: ContainerID) throws -> RestartHistory
    func saveExit(_ observed: ObservedExit) throws -> RestartHistory
    func handoffExit(_ observed: ObservedExit) throws
    func updateRestart(_ edit: RestartEdit) throws
    func supersedeIfReplaced(_ settlement: RestartSettlement) throws -> Bool
    func settleRestart(_ settlement: RestartSettlement) throws
}


/// A wall-clock time may postpone a verified restoration. It never authorizes a launch.
package struct AllocationWait: Equatable, Sendable {
    package let until: Date
    package let final: Bool

    package init(until: Date, final: Bool) {
        self.until = until
        self.final = final
    }
}


package protocol ReservationReader: Sendable {
    func reservations(validating services: Set<String>?) throws -> NetworkReservations
}

extension Controller: ReservationReader {}

package protocol NetworkStore: ReservationReader {
    var project: String { get }
    func load() throws -> Record?
    func owns(_ record: Record, projectID: ProjectID?) throws -> Bool
    func heldAllocation(_ id: ContainerID) throws -> Lease?
    func finishAllocation(_ completion: NetworkResolution) throws
    func pendingNetworkRelease(_ id: ContainerID) throws -> NetworkRelease?
    func reserveReturn(_ request: ReturnReservation) throws -> NetworkRelease
    func resolveNetworkRelease(_ receipt: NetworkResolution) throws
    func networkDefinition() throws -> NetworkDefinition
    func previousLinks() throws -> [Link]
    func allocationRevision(_ id: ContainerID, matching: NetworkRelease?) throws -> UInt64
    func reserveAcquisition(_ admission: AllocationAdmission) throws
    func beginAllocationDelivery(_ delivery: AllocationDelivery) throws
    func allocationRecoveryExhausted(_ id: ContainerID) throws -> Bool
    func allocationWait(_ id: ContainerID) throws -> AllocationWait?
    func postponeAllocation(_ attempt: RestorationAttempt, until deadline: Date) throws
    func finishAllocationRecovery(_ receipt: InactiveAllocation) throws
}


package enum ServiceObservation: Sendable, Equatable {
    case active(replaced: Bool)
    case achieved, failed, pending, detached
}

package struct AcknowledgementInventory: Sendable {
    package var pending = [PendingAcknowledgement]()
    package var issues = [String: Problem]()

    package init() {}
}

/// A journal reader or participant cannot admit another project change.
package protocol ProjectIntake: Sendable {
    func beginStarts(
        _ intents: [ProjectIntent],
        registration: consuming CandidateIntake.Registration
    ) throws -> [NetworkChange]
    func begin(
        _ change: NetworkChange,
        intent: ProjectIntent,
        declaration: NetworkReservations?,
        registration: consuming CandidateIntake.Registration
    ) throws -> NetworkChange
}


package protocol NetworkPreparationStore: Sendable {
    func candidate(_ transaction: TransactionID) throws -> CandidateSnapshot
    func bindNetwork(_ reservation: PrepareReservation) throws
}

package enum RetirementDelivery: Sendable {
    case initial, recovery
}

/// A decision worker may inspect and settle its own network transaction.
/// Publication, withdrawal and participant updates belong to other owners.
package protocol NetworkDecisionJournal: Sendable {
    var reviewClock: any LifecycleClock { get }
    func reserveDecision(_ attempt: DecisionAttempt) throws
    func adoptRemoteAbort(_ adoption: consuming AbortAdoption) throws
    func remoteAbort(_ id: TransactionID) throws -> RemoteAbort?
    var project: String { get }
    func retiringBindings(
        _ transaction: TransactionID,
        during: RetirementDelivery
    ) throws -> [Owner: NetworkBinding]
    func pendingAbort() throws -> TransactionID?
    func unconfirmedPrepare() throws -> PrepareTarget?
    func finishAbort(_ proof: AbortCompletion) throws
    func committed(_ transaction: TransactionID) throws -> Bool
    func committedChange(_ transaction: TransactionID) throws -> NetworkChange
}

package enum WithdrawalDisposition: Sendable { case local, remote }

package protocol ProjectJournal: NetworkPreparationStore, NetworkDecisionJournal {
    func observeService(
        _ target: CandidateMember,
        candidate: TransactionID,
        request: UUID?
    ) throws -> ServiceObservation
    func beginWithdrawal(_ permit: borrowing WithdrawalPermit, failure: String?) throws
    func hasUnsettledMember(_ target: ContainerID) throws -> Bool
    func checkWithdrawal(_ transaction: TransactionID, owner: Owner) throws
    func record(
        _ observation: ResourceObservation,
        from writer: CandidateWriter,
        against snapshot: CandidateSnapshot
    ) throws
    func resolveImages(
        _ images: [String: BootConfig],
        against snapshot: CandidateSnapshot
    ) throws -> ProjectIntent
    func verifiedImageReads(_ transaction: TransactionID, request: UUID) throws -> Bool
    func foregroundTargets(_ transaction: TransactionID) throws -> [String: ContainerID]
    func committedRemoval(_ id: TransactionID) throws -> (ProjectID, [String: ContainerID])
    func decide(_ proposal: borrowing ProjectDecision) throws
    func acknowledge(_ proof: DeliveredNotice) throws
    func acknowledgementInventory() throws -> AcknowledgementInventory
    func hasPendingAcknowledgement(_ notice: PendingAcknowledgement) throws -> Bool
    func isWithdrawing(_ candidate: CandidateSnapshot) throws -> Bool
    func settleWithdrawal(_ proof: WithdrawalSettlement) throws -> WithdrawalDisposition
    func activationDecision(_ transaction: TransactionID) throws -> ActivationDecision
    func publish(_ proof: PublicationProof) throws
    func finish(_ proof: OperationCompletion) throws
}

extension ProjectJournal {
    package func pendingAcknowledgements() throws -> [PendingAcknowledgement] {
        try acknowledgementInventory().pending
    }

}


/// One atomic persistence implementation supplies these capabilities at composition time.
package protocol ContainerStorage: DiskStore, StopIntake, StopStore, RestartStore, NetworkStore,
    ProjectJournal, RestartIntake
{
    var intake: any ProjectIntake { get }
    var disks: any DiskReclamation { get }
}
