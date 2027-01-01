import Domain
import Foundation
import Lifecycle
import NetworkAPI
import Synchronization

struct OperationID: Hashable, Sendable {
    let value: UUID
    init(_ value: UUID = UUID()) { self.value = value }
}


/// A claim protects resources. This scope tracks the request across surveys,
/// repairs and changes in the set of resources it needs.
final class OperationScope: Sendable {
    enum Phase: String, Sendable {
        case observing, waiting, preparing, acceptedStop, executing, revoked, expired, finished

        // Expiration revokes every permission. Only the owner of the
        // original demand needs to distinguish it from supersession.
        var authority: Self { self == .expired ? .revoked : self }
    }

    private struct State {
        var ticket: ProjectTicket?
        var phase = Phase.observing
        var dispatched = Set<Owner>()
        var delivered = Set<Owner>()
        var completed = Set<String>()
        var stopped = Set<String>()
        var stoppingAll = false
        enum Registration: Equatable {
            case pending
            case withdrawing(DecisionRetry)
            case withdrawn, bound
        }
        var registration = Registration.pending
        var registered: Bool { registration != .pending }
        var canBind: Bool { registration == .pending || registration == .withdrawn }
        var imageReady: ContinuousClock.Instant?
        var unsavedStop = false
        var observers = [AsyncStream<UUID>.Continuation]()
    }

    let id: OperationID
    let outputSession = ForegroundSession()
    let removalIssuer = RemovalIssuer()
    let command: CommandPreparation?
    let deadline: ContinuousClock.Instant
    private let state: Mutex<State>
    let imageReads = AsyncStream<TransactionID>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var phase: Phase { state.withLock { $0.phase.authority } }
    var expiredBeforeAdmission: Bool { state.withLock { $0.phase == .expired } }
    var registered: Bool { state.withLock { $0.registered } }
    var boundToTargets: Bool { state.withLock { $0.registration == .bound } }
    var orderedTargets: Set<String>? { state.withLock { $0.ticket?.launchTargets } }
    var generation: ProjectTicket.Generation? { state.withLock { $0.ticket?.generation } }
    var membership: ProjectMembership? { state.withLock { $0.ticket?.membership } }

    init(id: OperationID, command: CommandPreparation?, ticket: ProjectTicket?, now: ContinuousClock.Instant)
    {
        state = Mutex(State(ticket: ticket, unsavedStop: command?.action == .stop && ticket == nil))
        self.id = id
        self.command = command
        deadline = now + .seconds(30)
    }

    func watch(_ observer: AsyncStream<UUID>.Continuation?) {
        guard let observer else { return }
        let accepted = state.withLock { state in
            if !state.registered { state.observers.append(observer) }
            return state.registered
        }
        if accepted { observer.yield(id.value) }
    }

    fileprivate func didAccept() {
        let observers = state.withLock { state in
            state.registration = .bound
            defer { state.observers.removeAll() }
            return state.observers
        }
        for observer in observers { observer.yield(id.value) }
    }

    func overlaps(_ project: String, targets: Set<String>) -> Bool {
        guard let command, command.project == project else { return false }
        return state.withLock { state in
            guard let ticket = state.ticket else {
                return targets.isEmpty || command.targets.isEmpty
                    || !targets.isDisjoint(with: command.targets)
            }
            let pending = ticket.launchTargets.subtracting(state.completed)
            return targets.isEmpty ? !pending.isEmpty : !pending.isDisjoint(with: targets)
        }
    }

    var completed: Set<String> { state.withLock { $0.completed } }

    func settle(_ names: Set<String>) -> Set<String> {
        state.withLock { state in
            guard state.registration == .bound, let ticket = state.ticket else { return [] }
            let advanced = names.intersection(ticket.launchTargets).subtracting(state.completed)
            state.completed.formUnion(advanced)
            return advanced
        }
    }

    /// A running multi-service restart records stop intent per member.
    /// Before execution there is no replacement guest to compensate.
    @discardableResult
    func revoke(stopping targets: Set<String>? = nil) -> Bool {
        state.withLock { state in
            guard state.phase != .finished, state.phase.authority != .revoked else { return false }
            if state.phase == .executing, let targets,
                command?.action == .restart
                    || (command?.action == .start && state.registered && !targets.isEmpty
                        && (state.ticket?.launchTargets.count ?? 0) > 1)
            {
                if targets.isEmpty { state.stoppingAll = true }
                state.stopped.formUnion(targets)
                return false
            }
            state.phase = .revoked
            return true
        }
    }

    /// The controller has fenced the target. Only the caller's wait may now
    /// expire. Closing admission transfers the fence to controller shutdown.
    func acceptStop(persisted: Bool) {
        state.withLock { state in
            guard command?.action == .stop, state.phase == .observing else { return }
            state.phase = .acceptedStop
            state.unsavedStop = !persisted
        }
        if persisted { didAccept() }
    }

    fileprivate func ownsInterrupt(_ interrupt: StopInterruption?) -> Bool {
        state.withLock { state in
            guard let interrupt, state.phase == .executing else { return false }
            switch interrupt {
            case .persisted: return state.registered
            case .unsaved: return !state.registered && state.unsavedStop
            }
        }
    }

    enum StopDeadline { case accepted, unsaved, expired }

    func expireStop() -> StopDeadline {
        state.withLock { state in
            if state.registered { return .accepted }
            if state.unsavedStop { return .unsaved }
            state.phase = .revoked
            return .expired
        }
    }

    private func checkStop(_ state: State, at now: ContinuousClock.Instant) throws {
        guard command?.action == .stop, state.phase == .executing,
            state.registered || state.unsavedStop || now < deadline
        else { throw StopAdmissionExpired() }
    }

    fileprivate func checkStop(at now: ContinuousClock.Instant) throws {
        try state.withLock { try checkStop($0, at: now) }
    }

    /// A deadline cannot report rejection between the SQLite commit and
    /// publication of its receipt. An earlier unsaved fence survives expiry,
    /// but must not register a fresh request after the deadline.
    fileprivate func recordStop(
        _ request: OperationRequest,
        clock: any LifecycleClock,
        write: (OperationRequest?) throws -> SavedStops
    ) throws -> SavedStops {
        let saved = try state.withLock { state in
            let now = clock.now
            try checkStop(state, at: now)
            guard !state.registered, request.id == id.value, request.action == .stop else {
                throw StopAdmissionExpired()
            }
            do {
                let saved = try write(now < deadline ? request : nil)
                state.registration = now < deadline && !saved.members.isEmpty ? .bound : .pending
                return saved
            } catch let rejection as any StopRejection {
                throw rejection
            } catch {
                state.unsavedStop = true
                throw error
            }
        }
        if registered { didAccept() }
        return saved
    }

    func finish() {
        state.withLock { $0.phase = .finished }
        imageReads.continuation.finish()
    }

    fileprivate func acceptWithdrawal(
        _ owner: RemoteAbort,
        request: OperationRequest,
        intake: DecisionIntake,
        clock: any LifecycleClock
    ) throws -> DecisionRegistration {
        let (receipt, observers) = try state.withLock { state in
            try Task.checkCancellation()
            guard state.phase == .executing, !state.registered, clock.now < deadline,
                request.id == id.value, command?.action == .down
            else { throw CancellationError() }
            let receipt = try intake.accept(owner, for: request)
            state.registration = .withdrawing(receipt.key)
            defer { state.observers.removeAll() }
            return (receipt, state.observers)
        }
        for observer in observers { observer.yield(id.value) }
        return receipt
    }

    fileprivate func confirmWithdrawal(
        _ receipt: WithdrawalConfirmation,
        at now: ContinuousClock.Instant
    ) throws {
        try state.withLock { state in
            guard state.phase == .executing, state.registration == .withdrawing(receipt.key),
                command?.action == .down, receipt.key.operation == id.value, now < deadline
            else { throw CancellationError() }
            state.registration = .withdrawn
        }
    }

    fileprivate func acceptVacantSelection(
        _ request: OperationRequest,
        in store: any LifecycleStorage,
        clock: any LifecycleClock
    ) throws {
        try state.withLock { state in
            try Task.checkCancellation()
            guard state.phase == .executing, state.canBind, !state.stoppingAll, state.stopped.isEmpty,
                clock.now < deadline, command?.action == request.action, id.value == request.id
            else { throw CancellationError() }
            try store.admitVacantSelection(request)
            state.registration = .bound
        }
        didAccept()
    }

    private func requireOpen(_ state: inout State, now: ContinuousClock.Instant) throws {
        if state.phase == .acceptedStop { return }
        guard state.phase == .observing || state.phase == .waiting || state.phase == .preparing else {
            throw CancellationError()
        }
        guard now < deadline else {
            state.phase = .expired
            throw Problem("Timed out waiting for admission")
        }
    }

    func validate(at now: ContinuousClock.Instant) throws {
        try state.withLock { try requireOpen(&$0, now: now) }
    }

    func waiting() {
        state.withLock { state in
            if state.phase == .observing { state.phase = .waiting }
        }
    }

    private func verify(
        _ state: inout State,
        in store: any ProjectLookup,
        resources: [Resource],
        beforeMutation: Bool
    ) throws {
        do {
            try state.ticket?.validate(in: store, resources: resources, beforeMutation: beforeMutation)
            if beforeMutation { try state.ticket?.verifyDependencies(in: store, resources: resources) }
        } catch {
            state.phase = .revoked
            throw error
        }
    }

    func recheck(
        in store: any ProjectLookup,
        resources: [Resource] = [],
        at now: ContinuousClock.Instant
    ) throws {
        try state.withLock { state in
            try requireOpen(&state, now: now)
            try verify(&state, in: store, resources: resources, beforeMutation: false)
        }
    }

    func prepare(in store: any ProjectLookup, clock: any LifecycleClock) throws -> PreparationPermit {
        try state.withLock { state in
            try requireOpen(&state, now: clock.now)
            guard state.phase != .preparing else { throw Problem("Preparation already started") }
            try verify(&state, in: store, resources: [], beforeMutation: true)
            try requireOpen(&state, now: clock.now)
            state.phase = .preparing
            return PreparationPermit(scope: self)
        }
    }

    func admit(
        in store: any ProjectLookup,
        resources: [Resource],
        clock: any LifecycleClock
    ) throws -> CommandPermit {
        try state.withLock { state in
            try requireOpen(&state, now: clock.now)
            try verify(&state, in: store, resources: resources, beforeMutation: true)
            try requireOpen(&state, now: clock.now)
            state.phase = .executing
            return CommandPermit(scope: self, clock: clock)
        }
    }

    fileprivate func confirmImages(at now: ContinuousClock.Instant) throws {
        try state.withLock { state in
            guard state.registered, state.phase == .executing, command?.action == .up,
                state.imageReady == nil
            else { throw CancellationError() }
            state.imageReady = now
        }
    }

    /// Image resolution is a project effect *after* the immutable admission
    /// deadline has been checked. A confirmed image starts one dispatch window.
    fileprivate var dispatchDeadline: ContinuousClock.Instant {
        state.withLock { $0.imageReady.map { $0 + .seconds(30) } ?? deadline }
    }

    /// Stop and restart admission share this lock. The durable comparison
    /// also protects against a change made before this scope took the lock.
    fileprivate func acceptCandidate<Value: Sendable>(
        _ expected: RestartOperation?,
        clock: any LifecycleClock,
        write: () throws -> Value
    ) throws -> Value {
        try state.withLock { state in
            try Task.checkCancellation()
            guard state.phase == .executing, let command, state.canBind else { throw CancellationError() }
            guard clock.now < deadline else { throw Problem("Timed out waiting for admission") }
            if let expected {
                let targets = expected.targets
                guard command.action == .restart,
                    !state.stoppingAll, state.stopped.isDisjoint(with: targets.keys),
                    let original = state.ticket?.membership, original.id == expected.project,
                    ServiceSelection(command.targets).resolve(in: Set(original.services.keys))
                        == Set(targets.keys),
                    targets.allSatisfy({ original[$0.key] == .assigned($0.value.id) })
                else { throw CancellationError() }
            } else {
                guard command.action != .restart else { throw Problem("Missing restart authority") }
            }
            let candidate = try write()
            state.registration = .bound
            return candidate
        }
    }

    /// Only the synchronous dispatch decision runs here. A later stop can
    /// revoke further launches but cannot forget the attempt already issued.
    fileprivate func dispatch(
        _ owner: Owner,
        in membership: ProjectMembership,
        reserving: () throws -> Void
    ) throws {
        try state.withLock { state in
            guard state.phase == .executing, let command, command.includes(owner),
                !state.completed.contains(owner.service),
                !state.stoppingAll, !state.stopped.contains(owner.service), !state.dispatched.contains(owner)
            else { throw CancellationError() }
            guard let ticket = state.ticket else { throw CancellationError() }
            try ticket.verifyDispatch(owner, in: membership)
            try reserving()
            state.dispatched.insert(owner)
        }
    }

    fileprivate func withAllocation<Value>(for owner: Owner, _ body: () throws -> Value) throws -> Value {
        try state.withLock { state in
            guard state.phase == .executing, command?.includes(owner) == true,
                !state.completed.contains(owner.service), !state.stoppingAll,
                !state.stopped.contains(owner.service)
            else { throw CancellationError() }
            return try body()
        }
    }

    fileprivate func validateReply(_ owner: Owner) throws {
        try state.withLock { state in
            guard state.phase == .executing, state.dispatched.contains(owner),
                !state.stoppingAll, !state.stopped.contains(owner.service)
            else { throw CancellationError() }
        }
    }

    fileprivate func beginDelivery(_ owner: Owner, authorizing: () throws -> Void) throws {
        try state.withLock { state in
            guard state.phase == .executing, state.dispatched.contains(owner),
                !state.stoppingAll, !state.stopped.contains(owner.service), !state.delivered.contains(owner)
            else { throw CancellationError() }
            try authorizing()
            state.delivered.insert(owner)
        }
    }

    fileprivate func commit(_ decide: () throws -> Void) throws {
        try state.withLock { state in
            guard state.phase == .executing else { throw CancellationError() }
            try decide()
        }
    }
}


enum NetworkObservationPermit: Sendable {
    case preparation(PreparationPermit)
    case stop(CommandPermit)
    case decision(DecisionRegistration, DecisionDelivery)
    case restoration(RestorationBudget, project: String)

    func check(at now: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        switch self {
        case .preparation(let permit): try permit.check(at: now)
        case .stop(let permit): try permit.check(at: now)
        case .decision(let registration, let delivery): try delivery.requirePending(registration)
        case .restoration(let budget, let project):
            guard !budget.isAutomatic else { throw Problem("No manual restoration authority") }
            try budget.requireScope(project)
        }
    }
}

struct PreparationPermit: Sendable {
    fileprivate let scope: OperationScope
    var projectID: ProjectID? { scope.membership?.id }

    func require(_ command: CommandPreparation) throws {
        guard scope.command == command else { throw Problem("Mismatched preparation target") }
    }

    func recheck(in store: any ProjectLookup, clock: any LifecycleClock) throws {
        try scope.recheck(in: store, at: clock.now)
        try check(at: clock.now)
    }

    func check(at now: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        try scope.validate(at: now)
        guard scope.phase == .preparing else { throw CancellationError() }
    }
}


enum StopInterruption: Sendable {
    case persisted(SavedStops)
    case unsaved([UUID: ContainerID], any Error)

    var receipt: SavedStops? {
        if case .persisted(let saved) = self { return saved }
        return nil
    }

    var result: Result<SavedStops, Error> {
        switch self {
        case .persisted(let saved): .success(saved)
        case .unsaved(_, let error): .failure(error)
        }
    }

    func includes(_ identity: UUID, owner: Owner, disk: ContainerID, request: OperationRequest?) -> Bool {
        switch self {
        case .persisted(let saved):
            saved.members.contains(disk) && request?.targets[owner.service] == disk
        case .unsaved(let pinned, _):
            pinned[identity] == disk
        }
    }
}


/// A withdrawal can bind the live request once. It cannot launch,
/// reserve an allocation or dispatch a network operation.
struct WithdrawalIntake: Sendable {
    fileprivate let scope: OperationScope
    fileprivate let submission: OperationRequest
    fileprivate let clock: any LifecycleClock

    func belongs(to selection: RequestSelection) -> Bool { selection.matches(scope) }

    func accept(_ owner: RemoteAbort, through intake: DecisionIntake) throws -> DecisionRegistration {
        try scope.acceptWithdrawal(owner, request: submission, intake: intake, clock: clock)
    }
}

struct CommandPermit: CommandAuthority {
    fileprivate let scope: OperationScope
    fileprivate let clock: any LifecycleClock
    var id: OperationID { scope.id }
    private(set) var submission: OperationRequest?
    private(set) var interruptedStop: StopInterruption?
    private(set) var waits = ClaimWaits()
    private(set) var stopObservation: NetworkEpoch?

    func observingStop(in epoch: NetworkEpoch?) throws -> Self {
        guard submission?.action == .stop else { throw Problem("Not a stop request") }
        var observed = self
        observed.stopObservation = epoch
        return observed
    }

    func didAccept() { scope.didAccept() }

    func observeImageUse(_ candidate: CandidateSnapshot) {
        guard submission?.action == .up, candidate.intent.operation == id.value,
            candidate.finishedImageReads || !candidate.stagingKeys.isEmpty
        else { return }
        scope.imageReads.continuation.yield(candidate.request.id)
    }

    func imageCompletion(using delivery: ImageDelivery) -> ImageCompletion {
        delivery.completion(for: id.value, issuer: scope.removalIssuer)
    }

    func withdrawalIntake() throws -> WithdrawalIntake {
        guard let submission, submission.action == .down else { throw Problem("Missing retirement request") }
        return WithdrawalIntake(scope: scope, submission: submission, clock: clock)
    }

    func confirmWithdrawal(_ receipt: WithdrawalConfirmation) throws {
        try scope.confirmWithdrawal(receipt, at: clock.now)
    }

    func acceptVacantSelection(in store: any LifecycleStorage) throws {
        guard let submission, interruptedStop == nil else { return }
        try scope.acceptVacantSelection(submission, in: store, clock: clock)
    }

    func binding(
        _ request: OperationRequest,
        interruptedStop: StopInterruption? = nil,
        waits: ClaimWaits = ClaimWaits()
    ) throws -> Self {
        guard request.id == id.value, submission == nil,
            interruptedStop == nil || (request.action == .stop && scope.ownsInterrupt(interruptedStop))
        else { throw Problem("Foreign operation") }
        var bound = self
        bound.submission = request
        bound.interruptedStop = interruptedStop
        bound.waits = waits
        return bound
    }
    var membership: ProjectMembership? { scope.membership }
    var generation: ProjectTicket.Generation? { scope.generation }
    var deadline: ContinuousClock.Instant { scope.dispatchDeadline }

    func confirmImages(in project: ProjectResources) throws {
        let saved = try project.snapshot()
        guard saved.intent.operation == id.value, saved.decision == .open,
            !saved.intent.needsImages, saved.status.revision == 0
        else { throw Problem("Unconfirmed image resolution") }
        try scope.confirmImages(at: clock.now)
    }

    func check() throws {
        if submission?.action == .stop { return try check(at: clock.now) }
        guard scope.phase == .executing else { throw CancellationError() }
    }

    func check(at now: ContinuousClock.Instant) throws {
        try scope.checkStop(at: now)
    }

    func recordStop(_ write: (OperationRequest?) throws -> SavedStops) throws -> SavedStops {
        guard let submission else { throw StopAdmissionExpired() }
        return try scope.recordStop(submission, clock: clock, write: write)
    }

    func acceptCandidate<Value: Sendable>(_ write: () throws -> Value) throws -> Value {
        try scope.acceptCandidate(nil, clock: clock, write: write)
    }

    func acceptRestart<Value: Sendable>(
        _ expected: RestartOperation,
        write: () throws -> Value
    ) throws -> Value {
        try scope.acceptCandidate(expected, clock: clock, write: write)
    }

    func withAllocation<Value>(for owner: Owner, _ body: () throws -> Value) throws -> Value {
        try scope.withAllocation(for: owner, body)
    }

    func validateReply(_ owner: Owner) throws { try scope.validateReply(owner) }

    func beginDelivery(_ owner: Owner, authorizing: () throws -> Void) throws {
        let limit = deadline
        try scope.beginDelivery(owner) {
            guard clock.now < limit else { throw ExpiredLaunchWindow() }
            try authorizing()
        }
    }

    func dispatch(_ owner: Owner, in membership: ProjectMembership, reserving: () throws -> Void) throws {
        try scope.dispatch(owner, in: membership, reserving: reserving)
    }

    func commit(_ decide: () throws -> Void) throws {
        try scope.commit(decide)
    }
}
