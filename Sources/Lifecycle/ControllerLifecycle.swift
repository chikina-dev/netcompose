import CaseKinds
import Domain
import Foundation

struct VMDispatch: ~Copyable, Sendable {
    let generation: VMGeneration
    let boot: BootConfig

    let delivery: LaunchDelivery

    fileprivate init(record: Record, attempt: UUID, delivery: LaunchDelivery) {
        generation = VMGeneration(container: record.id, attempt: attempt)
        boot = record.boot
        self.delivery = delivery
    }
}

enum StopDecision: Equatable {
    case retire
    case reobserve
    case saveExit
    case absent
    case awaitingDispatch

    static func required(phase: ControllerLifecycle.Phase.Kind, exitPending: Bool) -> Self {
        switch phase {
        case .running, .stopping: .retire
        case .failed: .reobserve
        case .reserved, .launching: .awaitingDispatch
        case .absent, .creating, .created, .stopped, .exited, .removing:
            exitPending ? .saveExit : .absent
        }
    }
}


/// A live guest remains owned through cancellation, failed stops and late launch replies.
struct ControllerLifecycle: ~Copyable {
    @CaseKind
    enum Phase: ~Copyable {
        case absent, creating, created
        case reserved(UUID)
        case launching(LaunchPermit<AwaitingGuest>)
        case running(RuntimeSession)
        case stopping(RuntimeSession)
        case stopped, exited, removing
        case failed(RuntimeSession?)
    }

    private var phase: Phase
    private(set) var storage: Storage
    private(set) var owner: ContainerID?

    var isRetired: Bool { owner != nil && storage.record == nil }

    init(_ storage: Storage) {
        self.storage = storage
        owner = storage.record?.id
        switch storage {
        case .absent: phase = .absent
        case .available: phase = .stopped
        case .blocked: phase = .failed(nil)
        }
    }

    var phaseKind: Phase.Kind { phase.kind }

    var state: State {
        switch phaseKind {
        case .absent: .absent
        case .creating: .creating
        case .created: .created
        case .reserved: .starting
        case .launching: .starting
        case .running: .running
        case .stopping: .stopping
        case .stopped: .stopped
        case .exited: .exited
        case .removing: .removing
        case .failed: .failed
        }
    }

    var resident: RuntimeSession? {
        switch phase {
        case .running(let vm): vm
        case .stopping(let vm): vm
        case .failed(let vm): vm
        default: nil
        }
    }

    var removing: Bool { storage.removing }

    mutating func beginCreation() throws {
        guard owner == nil else { throw Problem("Controller already owned a disk") }
        try require(.preparing)
        phase = .creating
    }

    mutating func created(_ disk: consuming PreparedDisk) throws {
        try require(.prepared)
        owner = disk.id
        storage = .blocked(.unfinished(disk.take()))
        phase = .created
    }

    mutating func updateRecord(_ update: (inout Record) -> Void) {
        guard !removing, var record = storage.record else { return }
        update(&record)
        storage = .indexed(record)
    }

    mutating func reserve(_ id: UUID) throws -> LaunchPermit<ReadyToLaunch> {
        switch storage {
        case .available: break
        case .blocked(.unfinished) where phaseKind == .created: break
        default: throw Problem("No launchable disk")
        }
        var current = state
        let permit = try Lifecycle.reserveLaunch(from: &current, id: id)
        phase = .reserved(id)
        return permit
    }

    mutating func dispatch(
        _ permit: consuming LaunchPermit<ReadyToLaunch>,
        with reservation: consuming LaunchReservation
    ) throws -> VMDispatch {
        guard reservedID == permit.id, let record = storage.record,
            reservation.generation == VMGeneration(container: record.id, attempt: permit.id)
        else {
            throw Problem("Stale launch reservation")
        }
        let dispatch = VMDispatch(record: record, attempt: permit.id, delivery: reservation.delivery)
        phase = .launching(permit.dispatch())
        return dispatch
    }

    private var reservedID: UUID? {
        switch phase {
        case .reserved(let id): id
        default: nil
        }
    }

    private var pendingID: UUID? {
        switch phase {
        case .launching(let permit): permit.id
        default: nil
        }
    }

    private func matches(_ generation: VMGeneration) -> Bool {
        pendingID == generation.attempt && storage.record?.id == generation.container
    }

    mutating func accept(_ session: RuntimeSession) throws {
        guard matches(session.generation) else {
            throw Problem("Unexpected VM completion")
        }
        var prior: Phase = .failed(nil)
        swap(&prior, &phase)
        switch consume prior {
        case .launching(let permit):
            var current = State.starting
            try permit.confirm(session.id, in: &current)
            phase = .running(session)
        default:
            throw Problem("Launch was not dispatched")
        }
    }

    mutating func beginStop() throws -> RuntimeSession {
        guard let vm = resident else { throw Problem("Missing VM") }
        try require(.stopping)
        phase = .stopping(vm)
        return vm
    }

    mutating func retire(_ receipt: StoppedVM, exited: Bool = false) throws {
        guard resident?.generation == receipt.generation,
            storage.record?.id == receipt.generation.container,
            !exited || receipt.exit != nil
        else { throw Problem("Stale VM stop confirmation") }
        if exited {
            if state == .failed {
                guard case .blocked(let pending, _) = resident?.observation.result,
                    pending == receipt.generation, receipt.exit?.generation == pending.attempt
                else { throw Problem("Failed VM has no matching exit observation") }
            } else {
                try require(.exited)
            }
        }
        if state == .stopping { try require(.stopped) }
        phase = exited ? .exited : .stopped
    }

    mutating func cancelBeforeDelivery(_ generation: VMGeneration) throws {
        guard matches(generation) else { throw Problem("Stale VM dispatch cancellation") }
        phase = .failed(nil)
    }

    mutating func failedLaunch(_ receipt: StoppedVM) throws {
        guard matches(receipt.generation) else { throw Problem("Stale VM absence confirmation") }
        phase = .failed(nil)
    }

    mutating func retainIncomplete(_ session: RuntimeSession) throws {
        guard matches(session.generation) else { throw Problem("Stale VM recovery") }
        phase = .failed(session)
    }

    mutating func fail() { phase = .failed(resident) }


    mutating func reconcile(_ observed: Storage) throws {
        guard resident == nil, observed.record == storage.record else {
            throw Problem("Guest or storage changed during reconciliation")
        }
        storage = observed
        phase = observed.record == nil ? .absent : .stopped
    }

    mutating func restoreExit() {
        precondition(resident == nil && storage.record != nil && !removing)
        phase = .exited
    }

    mutating func markDeletion() {
        if let record = storage.record { storage = .blocked(.retiring(record)) }
    }

    mutating func beginRemoval() throws {
        guard resident == nil, removing else { throw Problem("Removal not authorized") }
        if state == .failed { phase = .stopped }
        try require(.removing)
        phase = .removing
    }

    mutating func removed() throws {
        try require(.removed)
        discardCreation()
    }

    mutating func discardCreation() {
        precondition(resident == nil)
        storage = .absent
        phase = .absent
    }

    private func require(_ event: Event) throws {
        guard Lifecycle.reduce(state, event) != nil else {
            throw Problem("Invalid transition: \(state) + \(event)")
        }
    }
}


/// A host reservation retry continues one authorization. It cannot authorize
/// another launch after a newer command has invalidated the original intent.
package struct RestorationAttempt: Equatable, Sendable {
    package let target: ContainerID
    package let afterDaemonRestart: Bool
    package let needsPool: Bool
    package let ports: Set<String>
    let revision: UInt64
    let reason: RecoveryPlanner.Restoration.Action
    let dependencies: LaunchDependencies
    package var dependencyTargets: [String: ContainerID] { dependencies.targets }
    package var diagnosticID: UUID { id }

    package var runningPrerequisites: Set<ContainerID> {
        guard case .requested = reason else { return [] }
        return Set(dependencies.targets.values)
    }
    fileprivate let id = UUID()

    /// A completed manual stop survives until activation. Only a cold policy
    /// attempt can inherit it, and a second stop invalidates that attempt.
    package func permitsAllocationWait(for record: Record, revision current: UInt64) -> Bool {
        guard record.id == target, revision == current else { return false }
        guard record.manuallyStopped else { return true }
        return afterDaemonRestart && reason == .policy
            && record.boot.spec.restart.restoreAfterDaemonRestart(manualStop: true)
    }
}


struct RestorationAuthority {
    private enum State {
        case idle
        case unclassified(ContainerID)
        case ready(RestorationAttempt)
        case waiting(RestorationAttempt)
    }

    private var state = State.idle

    var target: ContainerID? {
        switch state {
        case .idle: nil
        case .unclassified(let id): id
        case .ready(let attempt), .waiting(let attempt): attempt.target
        }
    }

    var current: RestorationAttempt? {
        switch state {
        case .idle, .unclassified: nil
        case .ready(let attempt), .waiting(let attempt): attempt
        }
    }

    enum Review { case classify, resume }

    func review(for id: ContainerID) -> Review? {
        guard target == id else { return nil }
        guard let current else { return .classify }
        return current.afterDaemonRestart ? .resume : nil
    }

    var isWaitingForDependencies: Bool {
        if case .waiting = state { return true }
        return false
    }

    func waitsForDependencies(of request: TransactionID) -> Bool {
        isWaitingForDependencies && current?.reason == .requested(request)
    }


    mutating func discover(_ id: ContainerID) {
        if current == nil { state = .unclassified(id) }
    }

    mutating func waitForDependencies() {
        if let current { state = .waiting(current) }
    }

    mutating func begin(
        _ target: ContainerID,
        afterDaemonRestart: Bool,
        revision: UInt64,
        reason: RecoveryPlanner.Restoration.Action,
        ports: Set<String>,
        dependencies: LaunchDependencies,
        needsPool: Bool = true
    ) -> RestorationAttempt {
        let attempt = RestorationAttempt(
            target: target,
            afterDaemonRestart: afterDaemonRestart,
            needsPool: needsPool,
            ports: ports,
            revision: revision,
            reason: reason,
            dependencies: dependencies
        )
        state = .ready(attempt)
        return attempt
    }

    func permits(_ attempt: RestorationAttempt, for target: ContainerID?) -> Bool {
        current == attempt && target == attempt.target
    }

    mutating func consume(_ attempt: RestorationAttempt, for target: ContainerID?) -> Bool {
        guard permits(attempt, for: target) else { return false }
        state = .idle
        return true
    }

    mutating func cancel() { state = .idle }
}
