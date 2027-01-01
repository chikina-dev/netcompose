import CaseKinds
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI

/// Keep the dependent VM itself as the source of absence. After a
/// partial write neither the service name nor the saved subset identifies
/// all the generations whose retirement is still outstanding.
package struct StopBlockers: Sendable {
    private var dependents = [VMGeneration: (String, LaunchScope)]()

    init() {}

    package init(_ members: [Controller]) async {
        for member in members {
            if let generation = await member.guest?.generation {
                insert(generation, name: member.owner.service, in: member.launches)
            }
        }
    }

    mutating func insert(_ generation: VMGeneration, name: String, in scope: LaunchScope) {
        dependents[generation] = (name, scope)
    }

    package var names: [String] {
        dependents.compactMap { generation, entry in
            entry.1.contains(generation) ? entry.0 : nil
        }.sorted()
    }

    var isEmpty: Bool { names.isEmpty }

    mutating func formUnion(_ other: Self) {
        dependents.merge(other.dependents) { current, _ in current }
    }
}


/// A later stop of the same disk belongs to a different group.
@Receipt
package struct StopCompletion: Sendable {
    package let owner: Owner
    package let id: ContainerID
    package let group: TransactionID
}

/// A stopped guest can authorize removal only in its own transaction.
@Receipt
package struct StoppedTarget: Sendable {
    package let allocation: Lease?
    package let owner: Owner
    package let id: ContainerID
    package let transaction: TransactionID
}

@Receipt
package struct ReplacementStop: Sendable {
    package let owner: Owner
    package let transaction: TransactionID
    package let id: ContainerID
    package let generation: UUID
}

/// Minted only by the controller after checking the current storage,
/// runtime generation and (when applicable) the matching network binding.
@Receipt
struct ActivationEvidence: Sendable {
    let owner: Owner
    let generation: VMGeneration
    let publication: LaunchPublication
    let scope: LaunchScope
    let state: PublicationProof.Guest
}


/// Only the current controller can bind a planned generation to its live source.
struct Preservation: Sendable {
    let owner: Owner
    let expected: PublishedGeneration
    let source: DependencySource
    let scope: LaunchScope

    fileprivate init(
        owner: Owner,
        expected: PublishedGeneration,
        source: DependencySource,
        scope: LaunchScope
    ) {
        self.owner = owner
        self.expected = expected
        self.source = source
        self.scope = scope
    }
}


/// One controller owns one writable disk. Lifecycle changes are FIFO even across
/// suspension points. Exec and status never hold the mutation slot.
@_spi(Orchestration) public actor Controller {
    package nonisolated let availability = DependencySource()
    private var lifecycle: ControllerLifecycle { didSet { updateAvailability() } }
    private var submitting = false
    private var submissions = [CheckedContinuation<Void, Never>]()
    private var runtimeState: State { lifecycle.state }
    var record: Record? { lifecycle.storage.record }
    fileprivate var guest: RuntimeSession? { lifecycle.resident }
    package var hasGuest: Bool { guest != nil }
    private var policyDelivery: RestartTicket?
    var hasRestartDeadline: Bool { restart.schedule.deadline != nil }
    var hasPendingDelivery: Bool { hasRestartDeadline || policyDelivery != nil }
    private var machine: ContainerRuntime?
    private var removing: Bool { lifecycle.removing }
    private var activation: Activation? { didSet { updateAvailability() } }
    private var publication: LaunchPublication? { activation?.publication }
    private(set) var lastExit: Int32?
    private(set) var failure: String?

    private nonisolated let files: any DiskStore
    private var restart: Restart {
        didSet {
            if oldValue.wakeup != restart.wakeup { publishDeadline() }
        }
    }
    nonisolated let restartIntake: any RestartIntake
    package nonisolated let disks: any DiskReclamation
    private nonisolated let stops: any StopStore
    nonisolated let stopIntake: any StopIntake
    nonisolated let projectIntake: any ProjectIntake
    nonisolated let journal: any ProjectJournal
    nonisolated let networkStore: any NetworkStore
    package nonisolated func pendingNetworkAbort() throws -> TransactionID? {
        try journal.pendingAbort()
    }

    package nonisolated func allocationWait(_ target: ContainerID) throws -> AllocationWait? {
        try networkStore.allocationWait(target)
    }

    package nonisolated func reservations(validating services: Set<String>?) throws -> NetworkReservations {
        try networkStore.reservations(validating: services)
    }

    package nonisolated let launches: LaunchScope
    package nonisolated let publications: ProjectPublications
    private let images: any ImageResolver & DiskUnpacker
    private let makeRuntime: @Sendable (ContainerID) -> ContainerRuntime
    package nonisolated let clock: any LifecycleClock

    var network: NetworkCoordinator
    private var exitRelease: ExitReconciliation? {
        didSet { if oldValue != exitRelease { publishDeadline() } }
    }
    private var releaseRetry: ReleaseRetry? {
        didSet { if oldValue != releaseRetry { publishDeadline() } }
    }
    package nonisolated let identity = UUID()
    private var stop = StopAuthority() {
        didSet {
            if oldValue.intent.needsWrite && !stop.intent.needsWrite && restart.pendingExit != nil {
                scheduleExitWrite()
            }
            updateAvailability()
        }
    }
    private var stopIntent: StopIntent { stop.intent }

    private var restoration = RestorationAuthority()
    private(set) var launchWait: LaunchWait? {
        didSet {
            if oldValue?.nextCheck != launchWait?.nextCheck { publishDeadline() }
        }
    }
    private enum LaunchOrigin: Equatable {
        case command, policy
        case interruptedRestart(TransactionID)
    }
    private var launchOrigin = LaunchOrigin.command
    private var lastDependencies: LaunchDependencies?
    private var restoring: RestorationAttempt?

    var restoredHistory: RestartHistory? {
        activation?.restoredHistory
    }

    private enum PendingDecision {
        case resolving(TransactionID)
        case confirming(TransactionID)
        case withdrawn(TransactionID)
        case removal(TransactionID)

        var transaction: TransactionID {
            switch self {
            case .resolving(let id), .confirming(let id), .withdrawn(let id), .removal(let id): id
            }
        }

        func accepts(_ id: TransactionID?, confirmation: ConfirmedCommit?) -> Bool {
            guard transaction == id else { return false }
            switch self {
            case .resolving: return false
            case .confirming: return confirmation != nil
            case .withdrawn: return confirmation == nil
            case .removal: return true
            }
        }

        var undecided: Bool {
            if case .resolving = self { return true }
            return false
        }
    }

    private var pendingDecision: PendingDecision?
    package var pendingTransaction: TransactionID? { pendingDecision?.transaction }

    private var mutations = MutationSlot()
    private var closing = false { didSet { updateAvailability() } }


    package init(
        storage files: any ContainerStorage,
        runtime: any RuntimeFactory,
        launches: LaunchScope,
        clock: any LifecycleClock = ContinuousClock(),
        publications: ProjectPublications = ProjectPublications()
    ) throws {
        self.files = files
        restart = Restart(store: files)
        restartIntake = files
        disks = files.disks
        stops = files
        stopIntake = files
        projectIntake = files.intake
        journal = files
        networkStore = files
        self.launches = launches
        self.publications = publications
        images = runtime
        makeRuntime = { [identity] in
            ContainerRuntime(
                container: $0,
                factory: runtime,
                clock: clock,
                launches: launches,
                controller: identity
            )
        }
        self.network = NetworkCoordinator(runtime: runtime)
        self.clock = clock

        let storage = try files.inspect()
        self.lifecycle = ControllerLifecycle(storage)
        if let record = storage.record { machine = makeRuntime(record.id) }
        switch storage {
        case .absent: break
        case .available(let saved):
            if let pending = try networkStore.pendingNetworkRelease(saved.id) {
                network.cleanup = .tracked(pending)
            }
            restart.bind(saved, history: try files.restartHistory(saved.id))
            lastExit = restart.history.lastExit?.code
        case .blocked(let issue):
            failure = issue.description
        }
    }


    package nonisolated var owner: Owner { Owner(project: files.project, service: files.service) }
    package var savedBoot: BootConfig? { record?.boot }
    package var restoreBoot: BootConfig? { lifecycle.storage.availableRecord?.boot }

    private var view: ControllerView { view(publication?.outcome) }

    private func view(_ outcome: ActivationLifecycle.Outcome?) -> ControllerView {
        ControllerView(
            owner: owner,
            phase: policyDelivery != nil && runtimeState == .failed ? .starting : runtimeState,
            storage: lifecycle.storage,
            execution: guest?.observation.current,
            activation: activation?.generation,
            publication: outcome,
            lease: lease,
            binding: binding,
            stop: stopIntent,
            closing: closing
        )
    }

    private func updateAvailability() {
        let stopping = closing || stopIntent != .none || stop.retirement != nil
        if stopping, let guest { VMObservation.closeAccess([guest.observation]) }
        guard !stopping, runtimeState == .running,
            let session = guest, let activation, activation.generation == session.generation
        else {
            availability.observe(nil)
            return
        }
        availability.observe(.init(observation: session.observation, gate: activation.publication))
    }

    package var state: State { view.state }

    package var status: ContainerStatus {
        let outcome = publication?.outcome
        let snapshot = ContainerStatus(
            identity: identity,
            service: owner.service,
            state: view(outcome).state,
            lastExit: lastExit,
            restartPending: pendingPolicyExit != nil,
            awaitingExitWrite: restart.canRetryPendingExit && record?.manuallyStopped == false
                && stopIntent == .none && !closing && !launches.isClosed
        )
        guard outcome == .pending else { return snapshot }
        switch snapshot.state {
        case .starting, .running, .exited: return snapshot.starting
        default: return snapshot
        }
    }

    package var interfaceSnapshot: (UUID, [Link])? { view.interfaces }

    package func observe(for action: Action = .up) throws -> Observation {
        guard !closing else { throw Problem("Daemon shutting down") }
        return snapshot
    }

    package func checkAdmission(for action: Action) throws {
        guard !isRetired else { throw Problem("Retired container controller: \(owner.service)") }
        if let record { _ = try launches.resident(record.id, ownedBy: identity) }
        guard action != .stop && action != .down else { return }
        if runtimeState == .running, view.state == .failed {
            throw Problem("Inconsistent container generation")
        }
        if pendingDecision?.undecided == true {
            throw Problem("Activation decision pending: \(owner.service)")
        }
        if restart.pendingExit != nil {
            throw Problem("Guest exit persistence pending: \(owner.service)")
        }
        if stopIntent.needsWrite {
            throw Problem("Stop intent not saved for \(owner.service). Retry stop first.")
        }
        let stopped = guest == nil && pendingDecision == nil ? record?.id : nil
        try files.checkAdmission(stopped: stopped)
        if case .dispatched = try pendingRestart() {
            throw Problem("Unconfirmed VM for \(owner.service). Stop the service before retrying.")
        }
    }

    private var publishedGeneration: PublishedGeneration? {
        guard let live = view.live, let publication else { return nil }
        return PublishedGeneration(live, publication: publication.transaction)
    }

    private var snapshot: Observation {
        Observation(
            owner: owner,
            state: runtimeState,
            prior: record,
            exit: exitSnapshot,
            published: publishedGeneration,
            hasGuest: guest != nil,
            links: lease?.links,
            removing: removing
        )
    }


    private var exitSnapshot: ExitSnapshot? {
        guard runtimeState == .exited else { return nil }
        return restart.snapshot(code: lastExit)
    }


    package func execute(_ arguments: [String], mode: Execution) async throws -> Int32 {
        guard !closing, !launches.isClosed,
            !arguments.isEmpty,
            let live = view.live, let guest, guest.generation == live.generation
        else {
            throw Problem("exec requires a running container and command")
        }

        if case .detached = mode { try verifyStorage() }
        return try await guest.execute(arguments, mode: mode)
    }

    /// Under the same mutation slot that admits a restart, a quiet log
    /// stream is terminal only when no owner can still issue a successor.
    package func canFinishFollowing(using permit: MutationPermit) throws -> Bool {
        try mutations.require(permit)
        if isRetired { return true }
        guard !closing, !launches.isClosed else { throw CancellationError() }
        let confirming = pendingDecision != nil || publication?.outcome == .pending
        guard policyDelivery == nil, restart.outlook(awaitingDecision: confirming) == .finished else {
            return false
        }
        guard !publications.isPreparing(owner.service) else { return false }
        if let id = record?.id, restoration.target == id { return false }
        if let id = record?.id, try journal.hasUnsettledMember(id) { return false }
        switch runtimeState {
        case .stopped, .exited, .absent:
            if case .requested(let request) = try pendingRestart() {
                if launchWait?.reason == .requested(request) || restoration.waitsForDependencies(of: request)
                {
                    return false
                }
                throw Problem("Restart request still pending for \(owner.service)")
            }
            if try restart.failedBeforeReplacement() {
                throw Problem("Restart failed before dispatch for \(owner.service)")
            }
            return guest == nil && stopIntent == .none
        case .failed:
            throw Problem(failure ?? "Unconfirmed VM state for \(owner.service)")
        case .creating, .created, .starting, .running, .stopping, .removing:
            return false
        }
    }

    package func openLogs() throws -> (ContainerStatus, FileHandle, FileHandle) {
        guard !publications.isPreparing(owner.service), view.canReadLogs else {
            throw Problem("No logs for \(owner.service)")
        }

        // Stop admission can precede this actor receiving its saved record.
        // Only the stop bit may differ while the same generation drains.
        try verifyStorage(readingPublishedLogs: true)
        let (out, err) = try files.openLogs()
        return (status, out, err)
    }


    package func readLogs(_ file: FileHandle, identity: UUID, upToCount limit: Int = 32768) throws -> Data? {
        guard self.identity == identity, !publications.isPreparing(owner.service), view.canReadLogs else {
            return nil
        }
        return try file.read(upToCount: min(32768, limit))
    }
}


/// Both inventory and decision reviews notify the same live owner. A stale
/// observation cannot follow a controller to another disk.
package struct ContainerReview: ResourceReconciliation {
    package enum Key: Equatable, Sendable {
        case container(UUID)
        case allocation(UUID)
    }
    let member: Controller
    let target: ContainerID?
    let snapshot: NetworkSnapshot
    var inspected = false
    var settled = false

    package func nextProposal() -> Key? {
        if !inspected { return .container(member.identity) }
        return settled ? nil : .allocation(member.identity)
    }

    package mutating func apply(_ key: Key) async throws {
        guard nextProposal() == key else { throw Problem("Stale container review") }
        try Task.checkCancellation()
        switch key {
        case .container:
            try await member.reviewContainer(target, observed: snapshot)
            inspected = true
        case .allocation:
            try await member.reviewAttachment(target, observed: snapshot)
            settled = true
        }
    }

    package func resolve() throws {
        guard settled else { throw Problem("Missing attachment observation") }
    }
}


extension Controller {
    package func attachmentReview(_ snapshot: NetworkSnapshot) -> ContainerReview {
        ContainerReview(member: self, target: record?.id, snapshot: snapshot)
    }

    package func reconcileAttachment(_ snapshot: NetworkSnapshot) async throws {
        try await attachmentReview(snapshot).converge(on: launches.resources, as: .containerReview(identity))
    }

    fileprivate func reviewContainer(_ target: ContainerID?, observed snapshot: NetworkSnapshot) async throws
    {
        let permit = await enter()
        defer { leave(permit) }
        guard record?.id == target else { throw Problem("Superseded VM observation") }
        if stop.unwritten != nil, guest != nil {
            guard stop.blockers.isEmpty, let target,
                let saved = try restoreLiveStop(for: target, using: permit)
            else { throw Problem("Live stop awaiting its original dependents") }
            try requireLocalStopOrder(saved, for: target)
            try await completeStop(.success(saved), using: permit)
        } else if stopIntent.needsWrite {
            try settleInactiveStop()
        }
        let restart = try pendingRestart()
        if case .dispatched(let attempt) = restart, pendingDecision == nil,
            !stopIntent.interruptsRestart, runtimeState == .running || runtimeState == .exited
        {
            try await retainRestart(attempt, observed: snapshot)
        }
        switch try RecoveryAction.plan(self.snapshot, restart: restart) {
        case .keep: break
        case .retryStop, .inspectStorage: try await reconcile()
        }
    }

    fileprivate func reviewAttachment(_ target: ContainerID?, observed snapshot: NetworkSnapshot) async throws
    {
        let permit = await enter()
        defer { leave(permit) }
        guard record?.id == target else { throw Problem("Superseded attachment observation") }
        if !hasGuest, savedRelease?.acquisition != nil {
            try await allocationReturn(using: permit).apply(to: self, using: permit)
            return
        }
        try await reconcileDetachedNetwork(snapshot, using: permit)
    }

    /// Derived from the owners; a missing journal row cannot mark an
    /// in-memory write complete. Timers with a valid next action are not debts.
    package enum Obligation: String, Sendable {
        case restore = "verify startup restoration"
        case saveStop = "save stop intent"
        case confirmStop = "confirm stopped VM"
        case retireExited = "confirm VM retirement after exit"
        case saveExit = "save guest exit"
        case withdraw = "complete launch withdrawal"
        case decision = "confirm launch decision"
        case observe = "network observation pending"
        case release = "release network"
    }

    private var workSources: ContainerWork {
        ContainerWork(
            stop: stop,
            restart: restart,
            publication: PublicationWork(
                withdrawing: activation?.phase == .reverting ? activation?.transaction : nil,
                decision: pendingDecision?.transaction ?? unpublishedExit?.transaction
            ),
            network: AttachmentWork(
                needsObservation: needsNetworkObservation,
                cleanup: network.cleanup,
                stoppedWithLease: guest == nil && lease?.links.isEmpty == false
                    && (stopIntent != .none || stop.confirmation != nil || record?.manuallyStopped == true)
            )
        )
    }

    private var unconfirmedExit: RuntimeSession? {
        guard runtimeState == .failed, let guest,
            case .blocked(let failed, _) = guest.observation.result,
            failed == guest.generation, failed.container == record?.id
        else { return nil }
        return guest
    }

    package var obligations: [Obligation] {
        var pending = workSources.pendingWork.map(\.obligation)
        if restorationReview == .classify { pending.append(.restore) }
        if let guest, case .retiring = guest.observation.current {
            pending.append(.retireExited)
        }
        return pending
    }

    package struct PendingWork: Sendable {
        package let target: ContainerID?
        package let transaction: TransactionID?
        package let needsReview: Bool
        package let releaseExhausted: Bool
        package let obligations: [Obligation]
        package let policyExit: UUID?
        package let retryAt: Date?
    }

    package var pendingWork: PendingWork {
        let exit = pendingPolicyExit
        let work = obligations
        return PendingWork(
            target: containerID,
            transaction: pendingTransaction ?? workSources.publication.withdrawing
                ?? workSources.publication.decision,
            needsReview: needsExitReview || restorationReview == .resume || nextDeadline != nil
                || !work.isEmpty,
            releaseExhausted: releaseExhausted,
            obligations: work,
            policyExit: exit?.generation,
            retryAt: exit == nil ? nil : restart.history.window?.earliest
        )
    }

    package func pendingWork(in state: NetworkSnapshot?) -> (PendingWork, [String]) {
        let work = pendingWork
        let checking = work.obligations.contains(.observe) || work.obligations.contains(.release)
        return (work, checking ? [] : unavailableInterfaces(in: state))
    }

    func verifyRecovery(in state: NetworkSnapshot) async throws -> ContainerID? {
        let permit = await enter()
        defer { leave(permit) }
        try verifyStorage()
        try RecoveryAction.verify(snapshot)
        guard publication?.isPublished != false || guest == nil else {
            throw Problem("Unpublished launch: \(owner.service)")
        }
        if record == nil, guest == nil, state.leases[owner] == nil, state.bindings[owner] == nil {
            network.lease = nil
            network.binding = nil
            network.cleanup = .clear
        }
        if let pending = obligations.first {
            throw Problem("Recovery pending for \(owner.service): \(pending.rawValue)")
        }
        guard state.leases[owner] == lease || (state.leases[owner] == nil && lease?.links.isEmpty == true)
        else { throw Problem("Network cleanup unconfirmed for \(owner.service)") }
        let unavailable = unavailableInterfaces(in: state)
        guard unavailable.isEmpty else {
            throw Problem("Unverified interfaces: " + unavailable.joined(separator: ", "))
        }
        return record?.id
    }

    func awaitLaunchDecision(_ transaction: TransactionID) {
        guard activation?.transaction == transaction, activation?.phase != .published,
            pendingDecision == nil
        else { return }
        if activation?.grant != nil {
            activation?.hold()
            pendingDecision = .resolving(transaction)
        } else {
            pendingDecision = .confirming(transaction)
        }
    }

    func awaitRemoval(_ transaction: TransactionID, matching target: ContainerID) {
        guard pendingDecision == nil, record?.id == target else { return }
        pendingDecision = .removal(transaction)
    }

    /// Settle ownership before the network can abort a provisional lease.
    func adoptDecision(
        _ transaction: TransactionID,
        committed: Bool,
        using permit: MutationPermit
    ) async throws -> MemberSettlement? {
        try mutations.require(permit)
        guard let pending = pendingDecision, pending.undecided else { return nil }
        guard let grant = activation?.grant, grant.transaction == transaction else {
            throw UnknownDecision(transaction: transaction)
        }
        let expected: ActivationDecision = committed ? .committed : .abortable
        guard pending.transaction == transaction, try journal.activationDecision(transaction) == expected
        else {
            throw UnknownDecision(transaction: transaction)
        }

        if committed {
            guard let current = try files.inspect().availableRecord, current.id == record?.id else {
                throw Problem("Activation owner changed")
            }
            // Adopting the decision and saving a later exit are distinct.
            // A failed exit write must never reapply the launch's initial history.
            try activation?.commit()
            if current.manuallyStopped {
                restart.activate(restoring: restoredHistory)
            } else {
                activateRecord()
            }
            pendingDecision = .confirming(transaction)
            try commitObservedExit()
            return nil
        }

        try journal.beginWithdrawal(WithdrawalPermit(transaction, participant: owner), failure: nil)
        if grant.replacesGuest {
            try commitObservedExit()
            if runtimeState == .exited, case .dispatched(let attempt) = try pendingRestart() {
                try await retainRestart(attempt)
                pendingDecision = .withdrawn(transaction)
                return nil
            }
        }
        return MemberSettlement(inherited: self, id: transaction, replacing: grant.replacesGuest)
    }

    func finishWithdrawalDecision(_ transaction: TransactionID) {
        guard pendingDecision?.transaction == transaction, activation?.grant == nil else { return }
        pendingDecision = .withdrawn(transaction)
    }

    package var isRetired: Bool { lifecycle.isRetired }
    package var containerID: ContainerID? { record?.id }

    package struct AttachedOwner: Sendable {
        package let identity: UUID
        package let container: ContainerID
        package let hasRuntimeWork: Bool
    }

    package func attachedOwner(matching reader: UUID) -> AttachedOwner? {
        guard identity == reader, !removing, let record else { return nil }
        return AttachedOwner(
            identity: reader,
            container: record.id,
            hasRuntimeWork: guest != nil || restart.isScheduled || policyDelivery != nil
                || restart.pendingExit != nil
        )
    }

    @CaseKind
    package enum ReconciliationIntent: Sendable {
        case resume
        case prepareCommand(superseding: Set<ContainerID>)

        enum RetryDisposition: CaseIterable { case resume, enqueue, cancel }

        func disposition(for id: ContainerID?) -> RetryDisposition {
            switch self {
            case .resume: return .resume
            case .prepareCommand(let targets):
                guard let id else { return .cancel }
                return targets.contains(id) ? .cancel : .enqueue
            }
        }
    }

    /// Reconciliation holds all relevant slots until the shared gate opens.
    /// An exit queued behind a slot is observed directly from Runtime.
    package static func publishRecovered(
        _ confirmation: ConfirmedCommit,
        among controllers: [Controller],
        networks: any NetworkService
    ) async throws {
        try await publishBatch(confirmation, among: controllers, networks: networks, disposition: .retain)
    }

    static func publishBatch(
        _ confirmation: ConfirmedCommit,
        among controllers: [Controller],
        networks: any NetworkService,
        disposition: PublicationProof.Disposition
    ) async throws {
        var pending = [Controller]()
        for controller in controllers where await controller.unpublished(for: confirmation.id) != nil {
            pending.append(controller)
        }
        let participants = pending
        try await withMutations(participants) { _ in
            try await BatchPublication.publishCommitted(
                confirmation,
                among: participants,
                networks: networks,
                disposition: disposition
            )
        }
    }

    package func retiringAllocation() async throws -> AllocationRelease? {
        let permit = await enter()
        defer { leave(permit) }
        guard removing, pendingDecision == nil, lease != nil || releasePending else { return nil }
        return try allocationReturn(using: permit)
    }

    package func confirmDecision(
        transaction: TransactionID?,
        confirmation: ConfirmedCommit?,
        removing: ContainerID?,
        foreground: ContainerID?,
        intent: ReconciliationIntent = .resume
    ) async throws {
        let permit = await enter()
        defer { leave(permit) }
        if let pendingDecision, !pendingDecision.accepts(transaction, confirmation: confirmation) {
            throw Problem("Unconfirmed project decision for \(owner.service)")
        }
        if let confirmation, transaction != confirmation.id || owner.project != confirmation.project {
            throw Problem("Stale decision")
        }
        if removing != nil && confirmation == nil { throw Problem("Unconfirmed deletion") }
        if let removing = removing ?? (self.removing ? record?.id : nil) {
            guard record == nil || record?.id == removing else { throw Problem("Removal owner changed") }
            if record != nil, let transaction, confirmation != nil {
                let decision = try CommittedRemoval(transaction, in: journal)
                try retire(decision, using: permit)
            } else if record != nil, self.removing {
                throw Problem("Disk retirement has not been confirmed")
            }
        } else if confirmation != nil, pendingDecision != nil || foreground != nil {
            if let foreground {
                guard record?.id == foreground, record?.manuallyStopped == true, guest == nil,
                    !stopIntent.needsWrite, !releasePending, lease?.links.isEmpty != false
                else { throw Problem("Unconfirmed foreground retirement for \(owner.service)") }
            }
            guard publication?.outcome != .pending else {
                throw Problem("Awaiting group publication for \(owner.service)")
            }
        }
        pendingDecision = nil
        try resumeWithdrawal()
        switch intent.disposition(for: record?.id) {
        case .cancel:
            // Preparing a command can fence an exit timer, but its admission
            // may still fail. Keep the independent host allocation attempt.
            if guest == nil { invalidate(preservingRestoration: true) }
        case .enqueue, .resume:
            if canRetry { _ = restart.confirmed(at: clock.now) }
        }
    }

    package func settleStoppedDispatch() async throws {
        let permit = await enter()
        defer { leave(permit) }
        guard record != nil, guest == nil, case .dispatched(let id) = try pendingRestart() else { return }
        guard runtimeState == .stopped else { throw Problem("Cannot confirm VM shutdown") }
        try verifyStorage()
        try restart.resolve(id)
    }

    package func pendingRestart() throws -> RestartIntent? {
        guard record != nil, !removing else { return nil }
        return try restart.pending()
    }

    /// The notice is only a scheduling hint. Recheck the durable reason before
    /// handing the original replacement to the same owner as startup recovery.
    package func waitingDependencies(for id: ContainerID) throws -> [Owner] {
        guard let wait = launchWait, wait.target == id, case .requested(let request) = wait.reason,
            record?.id == id, guest == nil, stopIntent == .none,
            try pendingRestart() == .requested(request)
        else { return [] }
        return wait.missing.map { Owner(project: owner.project, service: $0) }
    }

}


extension Controller {
    private func restorationDecision(
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>
    ) throws -> RecoveryPlanner.Restoration {
        try RecoveryPlanner.restoration(
            snapshot,
            restart: pendingRestart(),
            afterDaemonRestart: afterDaemonRestart,
            interrupted: interrupted,
            history: restart.history,
            awaitingDecision: pendingDecision != nil,
            stop: stopIntent
        )
    }

    /// Return whether the previous allocation observation was consumed.
    package func reconcileNetworkWork(beforeLaunch: Bool) async throws -> Bool {
        let permit = await enter()
        defer { leave(permit) }
        guard let pending = savedRelease,
            beforeLaunch || pending.acquisition != nil || pending.transfer != nil
        else { return false }

        do {
            let release = try allocationReturn(using: permit, origin: .automatic)
            try await release.apply(to: self, using: permit)
            network.unobserved = nil
            return true
        } catch {
            scheduleRelease()
            throw error
        }
    }

    package func planRestoration(
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>,
        resuming prior: RestorationAttempt?
    ) async throws -> RestorationAttempt? {
        let permit = await enter()
        defer { leave(permit) }
        if afterDaemonRestart, prior == nil, let id = record?.id {
            guard launches.allowsColdStart(id) else { return nil }
            if !interrupted.contains(id), guest == nil { restoration.discover(id) }
        }
        let attempt = try await planRestoration(
            afterDaemonRestart: afterDaemonRestart,
            interrupted: interrupted,
            resuming: prior,
            using: permit
        )
        if attempt == nil, afterDaemonRestart { restoration.cancel() }
        return attempt
    }

    private var restorationReview: RestorationAuthority.Review? {
        guard let id = record?.id, guest == nil, restoring == nil else { return nil }
        return restoration.review(for: id)
    }

    package var needsRestorationReview: Bool { restorationReview != nil }

    /// Closing the startup inventory prevents discovery. A failed read still
    /// belongs to the disk discovered before that boundary, until superseded.
    private func resumeClassification(for id: ContainerID) async throws {
        let permit = await enter()
        defer { leave(permit) }
        guard record?.id == id, restorationReview == .classify, !closing, !launches.isClosed,
            stopIntent == .none, try !journal.hasUnsettledMember(id)
        else { return }

        let attempt = try await planRestoration(
            afterDaemonRestart: true,
            interrupted: [],
            resuming: nil,
            using: permit
        )
        if attempt == nil { restoration.cancel() }
    }

    /// A missing timer is recoverable. Its saved deadline can only wake the
    /// original, still unconsumed reason, regardless of which scan found it.
    package func restorationWait(
        for id: ContainerID
    ) async throws -> (attempt: RestorationAttempt, wait: AllocationWait)? {
        if restorationReview == .classify { try await resumeClassification(for: id) }
        guard restoring == nil, let attempt = restoration.current, attempt.target == id,
            record?.id == id, guest == nil, !removing, !closing, !launches.isClosed,
            !releaseExhausted, stopIntent == .none, pendingDecision == nil,
            try networkStore.allocationRevision(id, matching: savedRelease) == attempt.revision,
            try restorationDecision(afterDaemonRestart: attempt.afterDaemonRestart, interrupted: []).action
                == attempt.reason
        else { return nil }
        if let wait = try networkStore.allocationWait(id) { return (attempt, wait) }
        // Losing the initial session precedes the first acquisition. The
        // startup reason is still unconsumed, even without a retry window.
        guard attempt.afterDaemonRestart, !restoration.isWaitingForDependencies,
            try !journal.hasUnsettledMember(id)
        else {
            return nil
        }
        return (attempt, AllocationWait(until: clock.wallNow, final: false))
    }

    package func claimRestartWait(for id: ContainerID) async throws -> (RestorationAttempt, [Owner]?)? {
        guard guest == nil, record?.id == id, !removing else { return nil }
        let permit = await enter()
        defer { leave(permit) }
        guard !closing, !launches.isClosed, record?.id == id, guest == nil,
            stopIntent == .none, pendingDecision == nil,
            try !journal.hasUnsettledMember(id),
            case .requested(let request) = try pendingRestart(),
            try !networkStore.allocationRecoveryExhausted(id)
        else { return nil }

        // The request is authoritative. A lost reverse index or an interrupted
        // observation of the old VM's retirement must not strand it.
        let prior = restoration.current
        guard
            let attempt = try await planRestoration(
                afterDaemonRestart: prior?.afterDaemonRestart ?? false,
                interrupted: [],
                resuming: prior,
                using: permit
            ), attempt.reason == .requested(request)
        else { return nil }
        if let wait = launchWait {
            guard wait.reason == .requested(request), wait.target == id,
                attempt.dependencies.project == wait.project, attempt.dependencyTargets == wait.dependencies
            else { throw Problem("Replacement wait changed") }
        }
        // Rediscovery restores the original observation. Publication may
        // have happened since then, so readiness belongs to the next review.
        let waiting = launchWait?.missing.map { Owner(project: owner.project, service: $0) }
        restoration.waitForDependencies()
        return (attempt, waiting)
    }

    package func retireReplacedWait(_ attempt: RestorationAttempt) throws -> Bool {
        guard case .requested(let request) = attempt.reason,
            restoration.permits(attempt, for: record?.id), !closing, !launches.isClosed,
            guest == nil, !removing, stopIntent == .none, pendingDecision == nil,
            let permit = claimIfAvailable()
        else { return false }
        defer { leave(permit) }
        return try retireReplacedRestart(request)
    }

    private func retireReplacedRestart(_ request: TransactionID) throws -> Bool {
        guard try restart.supersedeIfReplaced(request) else { return false }
        launchWait = nil
        restoration.cancel()
        return true
    }

    private func planRestoration(
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>,
        resuming prior: RestorationAttempt?,
        using permit: MutationPermit
    ) async throws -> RestorationAttempt? {
        try mutations.require(permit)
        guard let record, guest == nil else { return nil }
        if let prior {
            guard restoration.permits(prior, for: record.id) else { return nil }
            if runtimeState == .failed { try await reconcile() }
        }
        let decision = try restorationDecision(
            afterDaemonRestart: prior?.afterDaemonRestart ?? afterDaemonRestart,
            interrupted: interrupted
        )
        switch decision.action {
        case .keep: return nil
        case .policy, .requested, .retry:
            if case .requested(let request) = decision.action, try retireReplacedRestart(request) {
                return nil
            }
            let membership = try files.restorationMembership(for: record)
            let dependencies = LaunchDependencies(record.boot.spec.dependsOn, in: membership)
            let revision = try networkStore.allocationRevision(record.id, matching: savedRelease)
            let ports = Set(record.boot.spec.ports.map(\.endpoint))
            if let prior {
                guard prior.reason == decision.action, prior.dependencies == dependencies,
                    prior.ports == ports,
                    prior.revision == revision
                else {
                    restoration.cancel()
                    return nil
                }
                return prior
            }
            return restoration.begin(
                record.id,
                afterDaemonRestart: afterDaemonRestart,
                revision: revision,
                reason: decision.action,
                ports: ports,
                dependencies: dependencies,
                needsPool: !record.boot.spec.networks.isEmpty
            )
        }
    }

    package func reserveRestorationAllocation(
        _ attempt: RestorationAttempt,
        registration: NetworkRegistration?,
        budget: RestorationBudget
    ) async throws -> AllocationReservation? {
        let permit = await enter()
        defer { leave(permit) }
        guard let record, restoration.permits(attempt, for: record.id), guest == nil else {
            throw Problem("Restoration superseded")
        }
        guard !record.boot.spec.networks.isEmpty else { return nil }
        guard let registration else { throw Problem("Missing restoration registration") }
        let reservation = try network.reserveAllocation(
            registration,
            for: record,
            in: networkStore,
            revision: attempt.revision,
            timing: .recovery(budget.charge(for: owner, clock: clock))
        )
        network.cleanup = .tracked(reservation.pending)
        return reservation
    }

    package func receiveRestoration(
        _ result: Result<Lease, Error>,
        for attempt: RestorationAttempt,
        registration: NetworkRegistration?
    ) async throws -> Bool {
        let permit = await enter()
        defer { leave(permit) }
        // A superseding stop owns the cancellation record, even if it is
        // waiting for the network service to confirm its generation change.
        guard let record, restoration.permits(attempt, for: record.id), guest == nil else { return false }
        do {
            let allocation = try result.get()
            guard allocation.owner == owner else { throw OwnershipConflict(owner: owner) }
            if !record.boot.spec.networks.isEmpty {
                guard let registration, registration.accepts(allocation),
                    let pending = savedRelease, pending.acquisition?.original == registration.generation
                else { throw OwnershipConflict(owner: owner) }
                try clearRelease(.restored(allocation))
            }
            network.lease = allocation
            network.unobserved = nil
            return true
        } catch {
            if let pending = savedRelease, pending.acquisition != nil {
                network.lease = nil
                network.binding = nil
                do { try await cancelAcquisition(pending, using: permit) } catch {
                    scheduleRelease()
                }
            }
            throw error
        }
    }


    /// Neither stop nor down may assume a missing local lease proves absence.
    package func recoverStoppedNetwork(observed: NetworkSnapshot) async throws {
        let permit = await enter()
        defer { leave(permit) }
        try await recoverStoppedNetwork(observed: observed, using: permit)
    }

    private func recoverStoppedNetwork(observed: NetworkSnapshot, using permit: MutationPermit) async throws {
        try mutations.require(permit)
        guard guest == nil, let record, !removing else { return }
        if lease == nil, !releasePending, observed.leases[owner] != nil || observed.bindings[owner] != nil,
            let remote = try await network.inactiveLease(
                for: owner,
                record: record,
                storage: networkStore,
                observed: observed
            )
        {
            network.lease = remote
            try retainDiscoveredLease(remote, using: permit)
        }
        network.unobserved = nil
    }


    package func confirmInactiveRestoration(
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>,
        observed: NetworkSnapshot?,
        startup: NetworkSession.Ready? = nil
    ) async throws -> AllocationRelease? {
        let permit = await enter()
        defer { leave(permit) }
        return try await inactiveReturn(
            afterDaemonRestart: afterDaemonRestart,
            interrupted: interrupted,
            observed: observed,
            startup: afterDaemonRestart ? startup : nil,
            using: permit
        )
    }

    private func inactiveReturn(
        afterDaemonRestart: Bool,
        interrupted: Set<ContainerID>,
        observed: NetworkSnapshot?,
        startup: NetworkSession.Ready? = nil,
        using permit: MutationPermit
    ) async throws -> AllocationRelease? {
        try mutations.require(permit)
        guard guest == nil, let record = lifecycle.storage.availableRecord else { return nil }
        let decision = try restorationDecision(
            afterDaemonRestart: afterDaemonRestart,
            interrupted: interrupted
        )
        guard decision.action == .keep else { return nil }
        try resolvePriorDispatch(decision)

        guard restart.schedule.deadline == nil, pendingDecision == nil else { return nil }
        if let lease, let observed, observed.provisional.values.joined().contains(lease) {
            network.lease = nil
            network.binding = nil
            network.cleanup = .clear
        }
        if let observed {
            try await verifyUnheldObservation(observed, startup: startup, using: permit)
            try restorePendingRelease(from: observed, using: permit)
            try confirmUnheldAllocation(in: observed)
        }
        if let observed, lease == nil, !record.boot.spec.networks.isEmpty {
            network.lease = try await network.inactiveLease(
                for: owner,
                record: record,
                storage: networkStore,
                observed: observed
            )
        }
        if observed != nil { network.unobserved = nil }
        // A recovered lease may exist only on the peer. Put its return in
        // the journal before the VM receipt can complete a pending stop.
        if record.manuallyStopped, let group = try stops.pendingStop(for: record) {
            stop.awaitConfirmation(in: group)
            if let lease, !lease.links.isEmpty, savedRelease == nil,
                try networkStore.heldAllocation(record.id) == nil
            {
                try retainDiscoveredLease(lease, using: permit)
            }
            try confirmStopIfNeeded()
        }
        if lease != nil || releasePending {
            return try allocationReturn(
                using: permit,
                origin: .automatic,
                finishingRecovery: !record.boot.spec.networks.isEmpty
            )
        }
        if !record.boot.spec.networks.isEmpty, !needsNetworkObservation {
            try finishInactiveAllocation(record.id, using: permit)
        }
        return nil
    }

    /// A dependency may be waiting for its own host reservation. Keep the
    /// original launch intent, but do not retain an unused allocation.
    package func deferRestoration(_ attempt: RestorationAttempt) async throws -> AllocationRelease? {
        let permit = await enter()
        defer { leave(permit) }
        guard restoration.permits(attempt, for: record?.id), guest == nil else { return nil }
        restoration.waitForDependencies()
        return try allocationReturn(using: permit)
    }

    package func restorationClaim(
        _ attempt: RestorationAttempt,
        interrupted: Set<ContainerID>,
        using permit: MutationPermit
    ) throws -> CandidateIntake? {
        try mutations.require(permit)
        guard guest == nil, let record = lifecycle.storage.availableRecord,
            restoration.permits(attempt, for: record.id)
        else { return nil }
        try confirmStopIfNeeded()
        let decision = try restorationDecision(
            afterDaemonRestart: attempt.afterDaemonRestart,
            interrupted: interrupted
        )
        guard decision.action == attempt.reason, let membership = try files.membership(),
            attempt.dependencies.evaluate(record.boot.spec.dependsOn, in: membership, creating: nil)
                == .satisfied,
            restoring == nil
        else { throw Problem("Restoration superseded: \(owner.service)") }
        launchWait = nil
        try resolvePriorDispatch(decision)

        switch decision.action {
        case .keep: return nil
        case .retry(let generation):
            lastDependencies = attempt.dependencies
            try restoreRetry(generation)
            restoration.cancel()
            return nil
        case .requested(let request): launchOrigin = .interruptedRestart(request)
        case .policy: launchOrigin = .policy
        }
        restoring = attempt
        return CandidateIntake(restoring: owner, id: record.id, in: projectIntake)
    }

    package func releaseRestoration(_ attempt: RestorationAttempt) {
        guard restoring == attempt else { return }
        launchOrigin = .command
        restoring = nil
    }

    private func resolvePriorDispatch(_ decision: RecoveryPlanner.Restoration) throws {
        guard let attempt = decision.resolving else { return }
        try verifyStorage()
        try restart.resolve(attempt)
    }

    private func restoreRetry(_ generation: UUID) throws {
        guard restart.eligibleExit?.generation == generation else {
            throw Problem("Restart exit changed before recovery")
        }
        lifecycle.restoreExit()
        scheduleRetry(at: restart.restorationDeadline(using: clock))
    }
}


extension Controller {
    func closeAdmission() {
        closing = true
        cancelReleaseTimer()
    }

    func freezeForShutdown(using permit: MutationPermit) throws {
        try mutations.require(permit)
        guard closing else { throw Problem("Shutdown has not closed admission") }
        invalidate()
        restart.cancelExitTimer()
    }

    func retireForShutdown(_ permit: MutationPermit) async throws {
        try mutations.require(permit)
        guard closing, let resident = lifecycle.resident else { throw Problem("No shutdown owner") }
        try acceptRetirement(await resident.retire())
    }

    func saveShutdownStop(_ permit: MutationPermit) throws {
        try mutations.require(permit)
        guard closing, guest == nil else { throw Problem("VM shutdown unconfirmed") }
        // Shutdown has drained ordinary deliveries and observed retirement.
        // It can now take over an interrupt that was still awaiting its VM.
        if stopIntent == .interrupted, let group = stop.retirement {
            stop.awaitConfirmation(in: group)
        }
        try settleInactiveStop()
    }

    func saveShutdownExit(_ permit: MutationPermit) throws {
        try mutations.require(permit)
        guard closing, guest == nil else { throw Problem("VM shutdown unconfirmed") }
        try resolveShutdownExit()
        // A clean shutdown ends this daemon's automatic retry. It does not
        // supersede an accepted replacement still waiting for a dependency.
        if let record, !removing, !record.manuallyStopped { try restart.cancelOnShutdown() }
    }

    func stopCompletion() throws -> StopCompletion? {
        guard let record = lifecycle.storage.availableRecord, record.manuallyStopped,
            !removing, guest == nil, runtimeState != .starting, !needsNetworkObservation,
            let group = try stop.confirmation ?? stops.pendingStop(for: record)
        else { return nil }
        if let lease, !lease.links.isEmpty, savedRelease == nil,
            try networkStore.heldAllocation(record.id) != lease
        {
            throw Problem("Unrecorded network ownership for \(owner.service)")
        }
        try launches.requireAbsent(record.id)
        return StopCompletion(owner: owner, id: record.id, group: group)
    }

    private func confirmStopIfNeeded() throws {
        guard let completion = try stopCompletion() else { return }
        try stops.confirmStop(completion)
        if !stop.intent.needsWrite, stop.savedGroup == completion.group { stop.finish() }
    }

    /// Retry only an absent VM. Once the first write succeeds, a failed
    /// confirmation must retry the same group, never create a new stop.
    private func settleInactiveStop() throws {
        guard guest == nil, let current = lifecycle.storage.availableRecord else { return }
        if stopIntent.needsWrite {
            guard let pending = stop.unwritten, pending.record.id == current.id else {
                throw Problem("Missing original stop admission")
            }
            let saved = try resumeStop(pending)
            guard saved.members.contains(current.id) else { throw Problem("Missing stop receipt") }
            lifecycle.updateRecord { $0.manuallyStopped = true }
            stop.awaitConfirmation(in: saved.group)
        }
        if stop.confirmation != nil { try confirmStopIfNeeded() }
    }

    private func resolveShutdownExit() throws {
        guard let exit = restart.pendingExit else { return }
        // Shutdown can overtake the decision notification. The durable
        // candidate, not delivery of holdUndecided, owns a provisional exit.
        if let activation, activation.grant != nil, activation.phase != .published {
            switch try journal.activationDecision(activation.transaction) {
            case .committed:
                restart.activate(restoring: restoredHistory)
            case .abortable where activation.grant?.replacesGuest != true:
                restart.withdrawExit(exit.generation)
                return
            case .abortable: break
            case .unknown: throw UnknownDecision(transaction: activation.transaction)
            }
        }
        try restart.flushOnShutdown()
    }


    package var networkService: any NetworkService { network.networks }

    package func memberDemand(
        _ action: Action,
        spec: Spec?,
        using permit: MutationPermit,
        command: (any CommandAuthority)? = nil
    ) async throws -> Work? {
        try mutations.require(permit)
        // A stale cleanup request is already satisfied. It must not touch a
        // replacement which now occupies the same service name.
        if isRetired && (action == .down || action == .stop) { return nil }
        try checkAdmission(for: action)
        let snapshot = try observe(for: action)
        // No owner remains to admit to a second removal transaction.
        if action == .down, snapshot.state == .absent { return nil }
        var resolved: BootConfig?
        if action == .up, let spec {
            resolved = try await images.resolve(spec)
        }

        let change = try Change(action, current: snapshot, resolved: resolved)

        return Work(controller: self, change: change, permit: permit, command: command)
    }

    package func inheritStop(_ admission: StopSelection.Interruption, for disk: ContainerID) {
        guard let order = admission.take(disk, owner: identity, resident: guest?.generation),
            let request = interruptRestart(on: disk, order: order)
        else { return }
        switch admission.result {
        case .success(let saved): acknowledgeStop(request, persisted: saved)
        case .failure(let error):
            let waits = (error as? StopPersistenceFailure)?.waiting[owner.service]
            rejectStopWrite(request, waitingFor: waits ?? StopBlockers())
        }
    }

    package func inheritFailedRemoval(_ failure: RemovalIntakeFailure) -> Bool {
        guard let generation = guest?.generation, let order = failure.take(generation),
            let request = interruptRestart(on: generation.container, order: order)
        else { return false }
        let waits = launches.stopDependencies(among: failure.targets)
        rejectStopWrite(request, waitingFor: waits[owner.service] ?? StopBlockers())
        return true
    }

    func interruptRestart(
        matching expected: UUID? = nil,
        on disk: ContainerID? = nil,
        order: StopOrder = .admitted(TransactionID())
    ) -> StopRequest? {
        guard expected == nil || expected == identity,
            let record = lifecycle.storage.availableRecord, disk == nil || disk == record.id
        else { return nil }
        activation?.grant?.supersedeWithStop()
        restoration.cancel()
        launchWait = nil
        restart.invalidate()
        return stop.interrupt(record, order: order)
    }

    func rejectStopWrite(_ request: StopRequest, waitingFor dependents: StopBlockers = StopBlockers()) {
        stop.reject(request, attempt: guest?.id, waitingFor: dependents)
    }

    func acknowledgeStop(_ request: StopRequest, persisted: SavedStops) {
        guard stop.acknowledge(request, owner: record?.id, persisted: persisted) else { return }
        lifecycle.updateRecord { $0.manuallyStopped = true }
    }

    /// Freeze the issuing command and the original targets before network I/O.
    package func prepareRestart(
        _ work: Work,
        targets: [String: ContainerID],
        intake: CandidateIntake
    ) throws -> RestartSubmission {
        try intake.authorizeRestart(work)
        try validate(work)
        guard work.change.action == .restart, stopIntent == .none, let record,
            targets[owner.service] == record.id
        else { throw Problem("Restart owner no longer available") }
        try mutations.beginRestartSurvey(work.permit)
        return try RestartSubmission(work, targets: targets)
    }

    private func requireReplacement(
        _ expected: Replacement,
        for request: TransactionID,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        let next = try Replacement.evaluate(
            request: request,
            demand: pendingRestart(),
            hasGuest: hasGuest,
            stopping: stopIntent != .none
        )
        guard next == expected else {
            throw Problem("Restart superseded or awaiting confirmation: \(owner.service)")
        }
    }

    package func requireReplacementLaunch(_ request: TransactionID, using permit: MutationPermit) throws {
        try requireReplacement(.launch, for: request, using: permit)
    }

    package func waitForReplacement(
        _ request: TransactionID,
        dependencies: [String],
        deadline: ContinuousClock.Instant? = nil,
        using permit: MutationPermit
    ) throws {
        try requireReplacementLaunch(request, using: permit)
        guard !dependencies.isEmpty, let record,
            Set(dependencies).isSubset(of: record.boot.spec.dependsOn)
        else { throw Problem("Invalid restart dependencies") }
        let membership = try files.restorationMembership(for: record)
        launchWait = try LaunchWait(
            replacement: request,
            target: record.id,
            dependencies: LaunchDependencies(record.boot.spec.dependsOn, in: membership),
            missing: dependencies,
            deadline: deadline,
            now: clock.now
        )
    }

    @discardableResult
    package func stopForRestart(
        _ request: TransactionID,
        using permit: MutationPermit
    ) async throws -> ReplacementStop {
        try requireReplacement(.stopCurrent, for: request, using: permit)
        guard let prior = guest?.generation, prior.container == record?.id else {
            throw Problem("Missing replacement target")
        }
        invalidate()

        do {
            try await stopGuest()
            guard guest == nil, prior.container == record?.id else { throw Problem("Replacement changed") }
            return ReplacementStop(
                owner: owner,
                transaction: request,
                id: prior.container,
                generation: prior.attempt
            )
        } catch {
            fail(error)
            throw error
        }
    }


    package func cancelRestoration(_ attempt: RestorationAttempt) {
        if restoration.permits(attempt, for: record?.id) { restoration.cancel() }
    }

    package func permitsRestoration(_ attempt: RestorationAttempt) -> Bool {
        restoration.permits(attempt, for: record?.id)
    }

    package func predecessor(for item: Work) throws -> ProjectIntent.Predecessor? {
        try validate(item)
        let action = item.change.action
        guard action == .start || action == .restart, item.change.steps.contains(.start),
            launchOrigin == .command, let record
        else { return nil }
        guard restart.pendingExit == nil else { throw Problem("Exit persistence pending") }
        var requested: TransactionID?
        if action == .start, case .requested(let id) = try pendingRestart() { requested = id }
        let replacingRetry =
            guest == nil && !record.manuallyStopped
            && (restart.isScheduled || restart.history.unconsumed != nil)
        return ProjectIntent.Predecessor(
            target: record.id,
            request: requested,
            retry: replacingRetry ? restart.history : nil
        )
    }

    /// The storage transaction has already revoked this exact predecessor.
    package func adoptServiceHead(_ previous: ProjectIntent.Predecessor, using permit: MutationPermit) throws
    {
        try mutations.require(permit)
        guard record?.id == previous.target else { throw Problem("Service head changed") }
        restoration.cancel()
        launchWait = nil
        if previous.retry != nil {
            restart.activate(restoring: nil)
            restart.resetBackoff()
            invalidate()
        }
    }

    package func skipRestart(_ request: TransactionID, using permit: MutationPermit) async throws {
        try mutations.require(permit)
        guard guest == nil, record != nil, try pendingRestart() == .requested(request) else { return }
        try restart.cancelRequest(request)
    }


    // Enrollment consumes the slot once. Disk preparation and dispatch
    // subsequently address the same activation, even on a delayed wakeup.
    package func enroll(
        _ work: Work,
        allocation: Lease?,
        publication: LaunchPublication,
        waitingFor dependents: StopBlockers
    ) async throws {
        try validate(work)
        try mutations.dispatch(work.permit)
        let change = work.change
        // Removal first records the fence. Even a failed resident must
        // wait for the ordered retirement step before stopping its VM.
        if change.reconcile && (change.action != .down || guest == nil) { try await reconcile() }
        if let allocation { network.lease = allocation }
        if change.action == .down {
            try await activateRemovalStop(publication.transaction, waitingFor: dependents)
        }
        if change.steps.contains(.start) {
            stage(change, taking: allocation, publication: publication)
            invalidate(preservingRestoration: change.action == .up || restoring != nil)
            restart.resetBackoff()
        }
        if !change.steps.isEmpty { failure = nil }
    }

    func stagingInput(
        _ target: CandidateMember,
        transaction: TransactionID,
        using permit: MutationPermit
    ) throws -> (any DiskStore, BootConfig, any DiskUnpacker) {
        try mutations.require(permit)
        try checkLaunch()
        let current = try journal.candidate(transaction)
        guard record == nil, guest == nil, current.decision == .open, owner.service == target.name,
            current.status.members[target.name]?.target == target, current.intent.action == .up,
            let spec = current.intent.members[target.name], spec.demand == .create, let boot = spec.boot
        else { throw Problem("Staging permit superseded") }
        return (files, boot, images)
    }

    func discardStaging(
        _ target: CandidateMember,
        transaction: TransactionID,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        guard target.name == owner.service, record == nil, guest == nil else {
            throw Problem("Invalid staging withdrawal")
        }
        try files.discardStage(target.id, transaction: transaction)
    }

    func requestDisk(
        _ demand: DiskDeclaration,
        work: Work,
        transaction: TransactionID
    ) throws -> DiskDemand {
        try mutations.require(work.permit)
        guard activation?.transaction == transaction, activation?.generation == nil,
            let boot = work.change.boot
        else { throw Problem("Disk demand superseded") }
        try launches.check()
        switch demand {
        case .verify:
            guard let record, record.id == work.change.prior?.id else { throw Problem("Disk target changed") }
            try verifyStorage()
            return .verify(record.id)
        case .materialize:
            guard record == nil, work.change.steps.contains(.prepare) else {
                throw Problem("Storage already exists")
            }
            try lifecycle.beginCreation()
            activation?.grant?.disk = .preparing
            return .create(files, boot, images, transaction)
        case .checkpoint:
            guard let prior = work.change.prior, prior.id == record?.id, work.change.action == .up else {
                throw Problem("Log checkpoint owner changed")
            }
            return .checkpoint(files, prior)
        }
    }

    func acceptDisk(
        _ receipt: consuming DiskReceipt,
        for transaction: TransactionID,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        guard activation?.transaction == transaction else { throw Problem("Disk observation superseded") }
        switch consume receipt {
        case .verified(let id):
            guard id == record?.id else { throw Problem("Verified disk owner changed") }
        case .created(let prepared):
            activation?.grant?.disk = .created(prepared.id)
            machine = makeRuntime(prepared.id)
            try lifecycle.created(prepared)
            if let record { restart.bind(record, history: RestartHistory()) }
        case .checkpointed(let id):
            guard id == record?.id else { throw Problem("Log checkpoint changed") }
            activation?.grant?.disk = .checkpointed(id)
        }
    }

    private func candidateLaunch(
        _ registration: CandidateWriter,
        transaction: TransactionID,
        target: CandidateMember,
        using permit: MutationPermit
    ) throws -> VMDeclaration {
        try mutations.require(permit)
        guard let activation, activation.transaction == transaction, activation.generation == nil,
            let record, guest == nil, target == CandidateMember(owner.service, record.id)
        else { throw Problem("Launch owner changed") }

        let launch = try registration.launch(for: self)
        let request = launch.action == .restart ? transaction : nil
        let reason = try launchReason(.activation(request), action: launch.action)
        return VMDeclaration(
            record: record,
            reason: reason,
            transaction: transaction,
            command: launch.command,
            dependencies: launch.dependencies,
            registration: registration
        )
    }

    package func observeAttachment(
        _ registration: CandidateWriter,
        using permit: MutationPermit
    ) async throws -> Lease {
        guard case .allocation(let tx, let target) = registration.key else {
            throw Problem("Missing attachment registration")
        }
        let request = try candidateLaunch(registration, transaction: tx, target: target, using: permit)
        return try await AllocationResource.attachment(
            for: request,
            on: self,
            using: permit,
            registration: registration
        )
    }

    package func candidateDiskAvailable(_ work: Work, transaction: TransactionID) throws -> Bool {
        try mutations.require(work.permit)
        guard activation?.transaction == transaction, activation?.generation == nil,
            let record, record.id == work.change.prior?.id
        else { throw Problem("Disk declaration changed") }
        return try files.availableDirectory(for: record) != nil
    }

    package func dispatchMember(
        _ registration: CandidateWriter,
        attachment: Lease,
        using permit: MutationPermit
    ) async throws {
        guard case .container(let tx, let target) = registration.key else {
            throw Problem("Missing VM registration")
        }
        let request = try candidateLaunch(registration, transaction: tx, target: target, using: permit)
        try await VMReconciliation.dispatch(request, attachment: attachment, on: self, using: permit)
    }

    package func haltMember(for transaction: TransactionID, using permit: MutationPermit) async throws {
        try mutations.require(permit)
        if let guest {
            guard let record, let removal = stop.removal, removal.group == transaction
            else { throw Problem("Missing removal fence") }
            let resident = try launches.resident(record.id, ownedBy: identity)
            if let resident, !launches.ownsStop(transaction, for: resident) {
                throw StopSuperseded()
            }
            let members = try currentStopMembers(record, guest: guest, resident: resident, receipt: removal)
            try launches.requireStopOrder(for: owner.service, in: members)
        }
        try requireRetiredDependents()
        if runtimeState == .failed { try await reconcileAfterStopOrder() } else { try await stopGuest() }
    }

    package func rejectMember(
        _ error: any Error,
        publication: LaunchPublication,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        retireUnpublished(.notDispatched(publication))
        if let wait = error as? LaunchWait, record?.id == wait.target, guest == nil,
            case .requested(let request) = wait.reason, try pendingRestart() == .requested(request)
        {
            launchWait = wait
            return
        }
        fail(error)
    }

    package func observedAttempt(_ transaction: TransactionID, for id: ContainerID) throws -> UUID {
        guard let activation, activation.transaction == transaction, let generation = activation.generation,
            generation.container == id, guest?.generation == generation
        else { throw Problem("Launch did not establish the reserved generation") }
        return generation.attempt
    }

    package func activationStatus(_ transaction: TransactionID) -> ActivationStatus {
        guard let activation, activation.transaction == transaction else { return .absent }
        if let generation = activation.generation, guest?.generation == generation {
            return .resident(generation.container)
        }
        guard let record else { return .waitingForDisk }
        if let grant = activation.grant, case .unchanged = grant.disk, grant.preservesRestoration {
            return .waitingForLog
        }
        return .prepared(record.id)
    }

    private func stage(_ change: Change, taking reservation: Lease?, publication: LaunchPublication) {
        let release = change.action == .start && !releasePending && change.exit?.retryAt == nil
        let grant = LaunchRollback(
            transaction: publication.transaction,
            change: change,
            allocation: release ? lease : reservation
        )
        activation = Activation(publication, grant: grant)
        if case .interruptedRestart = launchOrigin {
            activation?.explicitRestart = true
        } else {
            activation?.explicitRestart = change.action == .restart
        }
    }

    func checkLaunch() throws {
        guard !closing, stopIntent == .none else { throw CancellationError() }
        try launches.check()
    }

    package func verifyStorage() throws {
        try verifyStorage(readingPublishedLogs: false)
    }

    private func verifyStorage(readingPublishedLogs: Bool) throws {
        let stored = try files.inspect()
        var expected = record
        if readingPublishedLogs, guest?.observation.isStopping == true, stored.record?.manuallyStopped == true
        {
            expected?.manuallyStopped = true
        }
        guard !stored.removing, stored.record == expected else {
            throw Problem("Container ownership changed: \(owner.service)")
        }
    }

    package func verifyRemoval() throws {
        guard !removing else { return }
        let stored = try files.inspect()
        guard stored.record == record else { throw Problem("Container ownership changed: \(owner.service)") }
        if stored.removing { lifecycle.markDeletion() }
    }

    package func stoppedTarget(for transaction: TransactionID) throws -> StoppedTarget {
        guard let record, guest == nil, !stopIntent.needsWrite,
            record.manuallyStopped || record.pendingCreation == true || removing,
            [.stopped, .exited, .created].contains(runtimeState)
        else { throw Problem("Stop unconfirmed for \(owner.service)") }
        try launches.requireAbsent(record.id)
        try verifyRemoval()
        let allocation = lease.flatMap { $0.links.isEmpty ? nil : $0 }
        return StoppedTarget(allocation: allocation, owner: owner, id: record.id, transaction: transaction)
    }

    func activationRecord(
        for transaction: TransactionID,
        using permit: MutationPermit
    ) throws -> ProjectDecision.Launch {
        try mutations.require(permit)
        try checkLaunch()
        guard let activation, let record, let resident = guest,
            activation.transaction == transaction, activation.generation == resident.generation,
            resident.generation.container == record.id
        else { throw Problem("Activation target changed") }

        guard let admission = activation.admission else { throw Problem("Missing launch admission") }
        try launches.validateReply(admission, for: owner, in: files.membership())
        try verifyStorage()
        return ProjectDecision.Launch(
            owner: owner,
            transaction: transaction,
            allocation: lease,
            record: record,
            restored: activation.restoredHistory,
            generation: resident.id,
            restartAttempt: activation.explicitRestart ? resident.id : nil
        )
    }

    func decisionEvidence(
        _ transaction: TransactionID,
        status: CandidateStatus.Member,
        preserving expected: PublishedGeneration?,
        using permit: MutationPermit
    ) throws -> DecisionEvidence? {
        try mutations.require(permit)
        guard status.target.name == owner.service else { throw Problem("Foreign decision participant") }
        if let expected {
            guard expected == publishedGeneration, expected.container == status.target.id else {
                throw Problem("Preserved VM changed: \(owner.service)")
            }
            try verifyStorage()
            return .preserved(
                Preservation(owner: owner, expected: expected, source: availability, scope: launches)
            )
        }
        if status.stopped { return .stopped(try stoppedTarget(for: transaction)) }
        if status.resident { return .launched(try activationRecord(for: transaction, using: permit)) }
        return nil
    }

    func requiresAdoption(_ transaction: TransactionID) throws -> Bool {
        guard let activation, activation.transaction == transaction else {
            throw Problem("Missing activation for committed transaction")
        }
        return activation.phase != .committed && activation.phase != .published
    }

    func commitLaunch(_ proof: ActivationCommit, using permit: MutationPermit) throws {
        try mutations.require(permit)
        guard proof.project == owner.project, let activation, activation.transaction == proof.id
        else { throw Problem("Activation target changed") }
        guard activation.phase != .committed && activation.phase != .published else { return }
        try self.activation?.commit()
        activateRecord()
    }

    var needsPublicationNetwork: Bool {
        guest != nil && record?.boot.spec.networks.isEmpty == false
    }

    func unpublished(for transaction: TransactionID) -> BatchPublication? {
        guard let activation, activation.transaction == transaction, !activation.publication.isPublished
        else { return nil }
        return activation.publication.batch
    }

    func evidence(
        for confirmation: ConfirmedCommit,
        network: NetworkSnapshot?
    ) async throws -> ActivationEvidence {
        guard confirmation.project == owner.project, let activation,
            activation.transaction == confirmation.id, activation.phase == .committed,
            try journal.activationDecision(confirmation.id) == .committed
        else { throw Problem("Unconfirmed activation for \(owner.service)") }
        return try await publicationEvidence(activation, network: network)
    }

    private func independentEvidence(
        for activation: Activation,
        observed: NetworkSnapshot?
    ) async throws -> ActivationEvidence {
        guard let target = activation.generation,
            try restart.pending() == .dispatched(target.attempt)
                || restart.history.dispatched == target.attempt
                || restart.history.lastExit?.generation == target.attempt
        else { throw Problem("Unconfirmed restart dispatch") }
        var snapshot = observed
        if guest != nil && activation.publication.batch.networkRequired && snapshot == nil {
            snapshot = try await network.networks.perform(.inspect)
        }
        return try await publicationEvidence(activation, network: snapshot)
    }

    private func publicationEvidence(
        _ launch: Activation,
        network snapshot: NetworkSnapshot?
    ) async throws -> ActivationEvidence {
        guard let expected = launch.generation, let record = lifecycle.storage.availableRecord,
            record.id == expected.container, activation?.publication === launch.publication,
            !stopIntent.needsWrite
        else { throw Problem("Activation owner changed: \(owner.service)") }

        if let session = guest {
            guard session.generation == expected,
                runtimeState == .running, !record.manuallyStopped
            else { throw Problem("Unverified VM generation for \(owner.service)") }
            if let receipt = try await session.observeForPublication() {
                try await consumeExit(receipt)
            }
        }

        try commitObservedExit()
        let outcome: PublicationProof.Guest
        switch runtimeState {
        case .running:
            if !record.boot.spec.networks.isEmpty {
                guard let snapshot, let binding, binding.id == expected.attempt,
                    binding.lease == lease, snapshot.isActive(binding),
                    snapshot.transactions[launch.transaction] == nil,
                    snapshot.registrations[owner]?.transaction == nil
                else { throw Problem("Unverified network for \(owner.service)") }
                try NetworkCoordinator.verifyOwner(
                    binding.lease,
                    record: record,
                    storage: networkStore,
                    in: snapshot
                )
            }
            outcome = .running
        case .exited:
            guard restart.history.lastExit?.generation == expected.attempt else {
                throw Problem("Unverified guest exit for \(owner.service)")
            }
            outcome = .exited
        case .stopped where record.manuallyStopped && guest == nil: outcome = .stopped
        default: throw Problem("Unverified activation for \(owner.service)")
        }

        try verifyStorage()
        return ActivationEvidence(
            owner: owner,
            generation: expected,
            publication: launch.publication,
            scope: launches,
            state: outcome
        )
    }


    private func activateRecord() {
        restoration.cancel()
        cancelReleaseTimer()
        network.cleanup = .clear
        restart.activate(restoring: restoredHistory)
        lifecycle.updateRecord {
            $0.manuallyStopped = false
            $0.pendingCreation = nil
        }
    }

    /// An unknown decision keeps the transaction open. After a verified
    /// abort, the controller owns any unfinished VM or disk cleanup.
    package enum Withdrawal: Sendable {
        case complete
        case retained(String)
        case unresolved(String)

        package var failure: String? {
            switch self {
            case .complete: nil
            case .retained(let detail), .unresolved(let detail): detail
            }
        }
    }

    /// Recheck the grant at each boundary. An unconfirmed VM keeps its
    /// disk and allocation even if other members have withdrawn.
    func claimWithdrawal(_ id: TransactionID, permit: MutationPermit) throws -> Bool {
        try mutations.require(permit)
        guard activation?.transaction == id, activation?.grant != nil else { return false }
        do {
            try journal.checkWithdrawal(id, owner: owner)
            guard
                let grant = try activation?.beginRollback(
                    resident: lifecycle.resident?.id,
                    stored: record?.id,
                    lease: lease?.id
                )
            else { throw Problem("Cannot verify launch withdrawal") }
            invalidate(preservingRestoration: grant.preservesRestoration)
            return true
        } catch {
            awaitLaunchDecision(id)
            throw error
        }
    }

    private func withdrawal(_ id: TransactionID, permit: MutationPermit) throws -> LaunchRollback {
        try mutations.require(permit)
        guard activation?.transaction == id, activation?.phase == .reverting,
            let grant = activation?.grant
        else { throw Problem("Withdrawal changed") }
        return grant
    }

    func withdrawalDemand(
        _ id: TransactionID,
        permit: MutationPermit,
        allocationObserved: Bool
    ) throws -> WithdrawalEffect {
        let grant = try withdrawal(id, permit: permit)
        if lifecycle.resident != nil { return .retireVM }
        if let expected = grant.allocation, !allocationObserved {
            if let current = lease ?? binding?.lease, current.id != expected {
                throw Problem("Withdrawal allocation changed")
            }
            return .release(try allocationReturn(using: permit, repair: false))
        }
        return .reclaim
    }

    func retireWithdrawalVM(_ id: TransactionID, permit: MutationPermit) async throws {
        let grant = try withdrawal(id, permit: permit)
        guard let resident = lifecycle.resident, resident.id == grant.attempt else {
            throw Problem("Withdrawal guest changed")
        }
        do {
            let receipt = try await resident.retire()
            try lifecycle.retire(receipt)
        } catch {
            fail(error)
            throw error
        }
    }

    func withdrawalStorage(
        _ id: TransactionID,
        permit: MutationPermit
    ) throws -> (LaunchRollback.Disk, any DiskStore) {
        let grant = try withdrawal(id, permit: permit)
        guard guest == nil else { throw Problem("Cannot retire a live disk") }
        try grant.disk.validate(record?.id)
        return (grant.disk, files)
    }

    func acceptWithdrawalDisk(
        _ id: TransactionID,
        progress: StorageLifecycle.Progress?,
        permit: MutationPermit
    ) throws {
        let grant = try withdrawal(id, permit: permit)
        switch grant.disk {
        case .unchanged, .checkpointed: break
        case .preparing:
            lifecycle.discardCreation()
            failure = nil
        case .created:
            guard let progress else { throw Problem("Missing disk retirement") }
            try acceptRemoval(progress, creation: true)
        }
        try finishWithdrawal(grant)
    }

    func rejectWithdrawalDisk(_ error: Error, permit: MutationPermit) throws {
        try mutations.require(permit)
        if runtimeState != .absent { fail(error) }
    }

    private func resumeWithdrawal() throws {
        guard guest == nil, activation?.phase == .reverting, let grant = activation?.grant else { return }
        switch grant.disk {
        case .unchanged:
            break
        case .checkpointed(let id):
            guard record?.id == id else { throw Problem("Withdrawal owner changed") }
            guard try !files.logsPending(id) else { return }
        case .preparing, .created:
            // Storage owns the unfinished creation until retirement.
            return
        }
        try finishWithdrawal(grant)
    }

    private func finishWithdrawal(_ grant: LaunchRollback) throws {
        restart.withdrawExit(activation?.generation?.attempt)
        try activation?.rolledBack()
        activation = nil
        if let exit = grant.previousExit, !stopIntent.interruptsRestart { restoreExit(exit) }
    }

    /// A failed metadata write may outlive the rollback that retained a
    /// successfully replaced VM. Its resident or confirmed exit must match the attempt.
    private func retainRestart(_ attempt: UUID, observed: NetworkSnapshot? = nil) async throws {
        let accepted = runtimeState == .running && lifecycle.resident?.id == attempt
        let retired = runtimeState == .exited && lifecycle.resident == nil
        guard let record = lifecycle.storage.availableRecord, !record.manuallyStopped,
            activation?.generation?.attempt == attempt,
            (accepted && binding?.id == attempt && binding?.lease == lease)
                || (retired && restart.history.lastExit?.generation == attempt)
        else { throw Problem("Restart attempt does not match the observed guest") }

        if accepted, !record.boot.spec.networks.isEmpty {
            let state: NetworkSnapshot
            if let observed {
                state = observed
            } else {
                state = try await network.networks.perform(.inspect)
            }
            try validateRestart(in: state)
        }
        try verifyStorage()
        guard let activation, activation.generation?.attempt == attempt else {
            throw Problem("Missing replacement activation")
        }
        let proof = try await independentEvidence(for: activation, observed: observed)
        guard let admission = activation.admission else { throw Problem("Missing replacement owner") }
        try launches.validateReply(admission, for: owner, in: files.membership())
        try activation.publication.batch.adoptReplacement(proof, using: restartIntake)
        try self.activation?.commit()
    }

    func replacementDemand(
        for transaction: TransactionID,
        using permit: MutationPermit
    ) async throws -> MemberSettlement.Replacement {
        try mutations.require(permit)
        guard !stopIntent.interruptsRestart else { return .settled }
        guard guest == nil else {
            guard runtimeState == .running else { throw Problem("VM shutdown is unconfirmed") }
            guard case .dispatched(let attempt) = try pendingRestart() else {
                throw Problem("Missing restart attempt")
            }
            // The replacement now owns any exit, even if persisting its
            // adoption fails and the project has to withdraw.
            activation?.hold()
            try await retainRestart(attempt)
            return .settled
        }
        if runtimeState == .failed { try await reconcile() }
        guard record != nil else { throw Problem("Restart target disappeared") }
        let decision = try restorationDecision(afterDaemonRestart: false, interrupted: [])
        // A request which never reached dispatch still belongs to recovery.
        guard let previous = decision.resolving else {
            if try pendingRestart() == nil, lease != nil || releasePending {
                return .returnAllocation(try allocationReturn(using: permit, repair: false))
            }
            return .settled
        }
        switch decision.action {
        case .keep, .requested:
            try resolvePriorDispatch(decision)
            return .returnAllocation(try allocationReturn(using: permit, repair: false))
        case .retry(let generation):
            try resolvePriorDispatch(decision)
            try restoreRetry(generation)
            return .settled
        case .policy: break
        }

        activation = nil
        // The prior dispatch stays durable until its successor is
        // reserved. Merely constructing a demand cannot consume it.
        guard let target = record?.id else { throw Problem("Missing replacement disk") }
        return .launch(
            IndependentDemand(target: target, source: .replacement(transaction, previous), command: nil)
        )
    }

    func recordReplacementFailure(_ error: Error, using permit: MutationPermit) throws {
        try mutations.require(permit)
        fail(error)
    }

    /// A local observation can retry a solitary VM. Only the group owner
    /// can establish that a peer still due for a stop is not a dependent.
    private func reconcile() async throws {
        if guest != nil, let record {
            try requireRetiredDependents()
            if let group = try stops.pendingStopGroup(for: record) {
                try requireLocalStopOrder(group, for: record.id)
            }
        }
        try await reconcileAfterStopOrder()
    }

    private func requireRetiredDependents() throws {
        guard stop.blockers.isEmpty else {
            throw Problem("Live stop awaiting its original dependents")
        }
    }

    private func requireLocalStopOrder(_ saved: SavedStops, for id: ContainerID) throws {
        guard saved.members == [id] else {
            throw Problem("Waiting for ordered stop of \(owner.service)")
        }
    }

    private func reconcileAfterStopOrder() async throws {
        let permit = try mutations.current()
        try await verifyAbsence(using: permit)
        if let record, record.pendingCreation == true, let lease {
            exitRelease = ExitReconciliation(
                source: .unused(record.id),
                allocation: lease.id,
                deadline: clock.now
            )
        }
        try reconcileStorage(using: permit)
    }

    private func verifyAbsence(using permit: MutationPermit) async throws {
        try mutations.require(permit)
        guard let resident = lifecycle.resident else { return }
        try acceptRetirement(await resident.retire())
        if restart.pendingExit != nil { try commitObservedExit(suppressRetry: true) }
    }

    func reconcileStorage(using permit: MutationPermit) throws {
        try mutations.require(permit)
        guard guest == nil else { throw Problem("Storage is still in use") }
        let stored = try removing ? lifecycle.storage : files.inspect()
        try lifecycle.reconcile(stored)
        failure = nil
    }

    private func currentStopMembers(
        _ record: Record,
        guest: RuntimeSession?,
        resident: VMGeneration?,
        receipt: SavedStops
    ) throws -> Set<ContainerID> {
        // The runtime can finish before its notification reaches this slot.
        if let guest, resident != guest.generation {
            guard resident == nil, case .absent(let stopped) = guest.observation.current,
                stopped.generation == guest.generation
            else { throw Problem("Stop generation changed") }
        }
        if record.pendingCreation == true {
            if let guest, !receipt.admittedVMs.contains(guest.generation) {
                throw Problem("Unverified creation stop")
            }
            return receipt.members
        }
        guard receipt.members.contains(record.id), let group = try stops.pendingStopGroup(for: record),
            group.group == receipt.group
        else { throw Problem("Unverified stop receipt") }
        return group.members
    }

    /// Keep the accepted group through a blocked dependency or failed
    /// VM retirement. Neither one is evidence that the guest is absent.
    @discardableResult
    package func retainStop(
        _ saved: Result<SavedStops, Error>,
        waitingFor blockers: StopBlockers,
        using permit: MutationPermit
    ) throws -> Set<ContainerID> {
        try mutations.require(permit)
        var members = Set<ContainerID>()

        if let record {
            let resident = try launches.resident(record.id, ownedBy: identity)
            if case .success(let receipt) = saved {
                members = try currentStopMembers(record, guest: guest, resident: resident, receipt: receipt)
            }
        }
        switch saved {
        case .success(let persisted):
            supersedeLaunchForStop()
            if let record, persisted.members.contains(record.id) {
                lifecycle.updateRecord {
                    $0.manuallyStopped = true
                    $0.pendingCreation = nil
                }
                stop.awaitRetirement(in: persisted.group, waitingFor: blockers)
            } else {
                stop.finish()
            }
        case .failure(let error):
            guard let record else {
                stop.finish()
                return []
            }
            var remaining = blockers
            let recovery: StopRecovery?
            if let failed = error as? StopPersistenceFailure {
                if let waits = failed.waiting[owner.service] { remaining.formUnion(waits) }
                recovery = failed.recoveries[identity]
            } else {
                recovery = stop.unwritten
            }
            guard let recovery, recovery.record.id == record.id,
                recovery.attempt == guest?.id || stop.unwritten?.order == recovery.order
            else {
                throw Problem("Missing or stale stop admission: \(error)")
            }
            if error is StopPersistenceFailure, let generation = guest?.generation {
                guard launches.ownsStop(recovery.order.group, for: generation) else { throw StopSuperseded() }
            }
            supersedeLaunchForStop()
            stop.retain(recovery, waitingFor: remaining)
        }
        return members
    }

    private func supersedeLaunchForStop() {
        activation?.grant?.supersedeWithStop()
        invalidate()
    }

    package var residentAttempt: UUID? { guest?.generation.attempt }

    private func resumeStop(_ recovery: StopRecovery) throws -> SavedStops {
        // The store verifies the current head and assignment. A sibling
        // may already have admitted a newer removal for the entire group.
        if let saved = try stops.pendingStopGroup(for: recovery.record) { return saved }
        guard stop.predecessor == nil else { throw Problem("Missing prior stop group") }
        return try stops.resumeStop(recovery)
    }

    package var needsLiveStopReview: Bool {
        stop.unwritten != nil && !stop.awaitingWriteResult && guest != nil
    }

    /// Restore the original live owner's fence before the ordinary stop
    /// queue retries retirement. A saved group always keeps its own ID.
    package func restoreLiveStop(for id: ContainerID) throws -> SavedStops? {
        guard needsLiveStopReview, let permit = claimIfAvailable() else { return nil }
        defer { leave(permit) }
        return try restoreLiveStop(for: id, using: permit)
    }

    private func restoreLiveStop(
        for id: ContainerID,
        using permit: MutationPermit
    ) throws -> SavedStops? {
        try mutations.require(permit)
        guard !closing, !launches.isClosed, !removing, !stop.awaitingWriteResult, stopIntent.needsWrite,
            let retry = stop.unwritten, let guest, guest.id == retry.attempt,
            guest.generation.container == id, stop.blockers.isEmpty,
            lifecycle.storage.availableRecord?.id == id, retry.record.id == id
        else { return nil }
        let saved = try resumeStop(retry)
        try retainStop(.success(saved), waitingFor: StopBlockers(), using: permit)
        return saved
    }

    package nonisolated func pendingStop(for record: Record) throws -> TransactionID? {
        try stops.pendingStop(for: record)
    }

    package func pendingStopReview(for id: ContainerID) throws -> SavedStops? {
        _ = try launches.resident(id, ownedBy: identity)
        guard !closing, !launches.isClosed, !removing, !stop.awaitingWriteResult,
            let record = lifecycle.storage.availableRecord, record.id == id,
            let pending = try stops.pendingStopGroup(for: record)
        else { return nil }
        // A prior local group cannot veto a newer, verified acceptance.
        if stop.savedGroup == pending.group && !stop.blockers.isEmpty { return nil }
        return pending
    }

    /// A scan can finish VM retirement while the admitted command waits for
    /// its delivery slot. Only the original command may reuse that observation.
    package func observedStop(_ receipt: SavedStops, for work: Work) throws -> Bool {
        try validate(work)
        guard work.change.action == .stop, let request = work.command?.submission,
            request.action == .stop, let record, receipt.members.contains(record.id),
            request.targets[owner.service] == .some(record.id),
            guest == nil, runtimeState != .starting, !removing, !stopIntent.needsWrite
        else { return false }
        try launches.requireAbsent(record.id)
        let completion = StopCompletion(owner: owner, id: record.id, group: receipt.group)
        return try stops.observedStop(completion, request: request.id)
    }

    package func completeStop(
        _ saved: Result<SavedStops, Error>,
        using permit: MutationPermit
    ) async throws {
        let members = try retainStop(saved, waitingFor: StopBlockers(), using: permit)
        var failures = [String]()
        if case .failure(let error) = saved {
            let message = "Could not save stop intent for \(owner.service): \(error)"
            // A failed narrower request cannot decide the older group's order.
            if !stop.blockers.isEmpty {
                let problem = Problem(message)
                fail(problem)
                throw problem
            }
            failures.append(message)
        }

        try requireRetiredDependents()
        try launches.requireStopOrder(for: owner.service, in: members)
        do {
            switch StopDecision.required(phase: lifecycle.phaseKind, exitPending: restart.pendingExit != nil)
            {
            case .retire: try await stopGuest()
            case .reobserve: try await reconcileAfterStopOrder()
            case .saveExit: scheduleExitWrite()
            case .absent: break
            case .awaitingDispatch: throw Problem("VM dispatch not yet settled")
            }
            if case .success(let persisted) = saved, let record, !removing {
                // An interrupt that arrived during retirement owns its own write.
                if persisted.members.contains(record.id), stopIntent == .none,
                    stop.retirement == persisted.group
                {
                    stop.awaitConfirmation(in: persisted.group)
                    try confirmStopIfNeeded()
                }
                try resumeWithdrawal()
            }
        } catch {
            failures.append(failures.isEmpty ? "\(error)" : "VM shutdown unconfirmed: \(error)")
        }
        if !failures.isEmpty {
            let problem = Problem(failures.joined(separator: ". "))
            fail(problem)
            throw problem
        }
    }

    package func stoppedAllocation(
        using permit: MutationPermit,
        epoch: NetworkEpoch? = nil,
        accepted: SavedStops? = nil
    ) async throws -> AllocationRelease {
        try mutations.require(permit)
        // The pre-admission session is only a fence. Reobserve the binding
        // after this exact VM stopped, under the owner's mutation slot.
        let authority: AllocationRelease.Authority
        if let accepted, let grant = accepted.returnGrant, let record, accepted.members.contains(record.id),
            try stops.authorizesReturn(record, group: accepted.group)
        {
            authority = .stop(grant)
        } else {
            authority = .automatic
        }
        if needsNetworkObservation, let epoch {
            guard guest == nil, let current = record, current.manuallyStopped,
                let group = stop.confirmation, try stops.pendingStop(for: current) == group
            else { throw Problem("Missing network stop owner") }
            let observed = try await network.networks.perform(.inspect)
            try epoch.verify(observed)
            guard guest == nil, current == record, try stops.pendingStop(for: current) == group else {
                throw Problem("Stop owner changed during network observation")
            }
            try await reconcileDetachedNetwork(observed, using: permit)
            try await recoverStoppedNetwork(observed: observed, using: permit)
            try confirmStopIfNeeded()
        }
        guard !needsNetworkObservation else {
            throw PendingNetworkRelease(details: ["Network ownership unconfirmed for \(owner.service)."])
        }
        return try allocationReturn(using: permit, origin: authority, repair: releasePending)
    }

    private func acceptRemovalFailure(
        _ generation: VMGeneration,
        group: TransactionID,
        waitingFor blockers: StopBlockers
    ) {
        guard guest?.generation == generation, let record, record.id == generation.container,
            launches.ownsStop(group, for: generation), stop.removal?.group != group
        else { return }
        supersedeLaunchForStop()
        let pending = StopRecovery(order: .removal(group), record: record, attempt: generation.attempt)
        stop.retain(pending, waitingFor: blockers)
    }

    private func activateRemovalStop(
        _ transaction: TransactionID,
        waitingFor dependents: StopBlockers
    ) async throws {
        guard let current = lifecycle.storage.availableRecord else { return }
        _ = try launches.resident(current.id, ownedBy: identity)
        let saved: SavedStops
        do {
            saved = try stops.activateRemovalStop(RemovalStopRequest(current, transaction: transaction))
        } catch let failure as RemovalStopWriteFailure {
            guard failure.targets.contains(current.id) else { throw StopSuperseded() }
            launches.closeAccess(to: failure.targets, group: transaction)
            let waiting = launches.stopDependencies(among: failure.targets)
            let recovery = StopRecovery(order: .removal(transaction), record: current, attempt: guest?.id)
            await launches.handOffRemoval(transaction, members: failure.targets, waiting: waiting)
            throw StopPersistenceFailure(
                recoveries: [identity: recovery],
                waiting: waiting,
                cause: failure.cause
            )
        }
        guard saved.group == transaction, saved.members.contains(current.id) else { throw StopSuperseded() }
        launches.closeAccess(to: saved.members, group: saved.group)
        supersedeLaunchForStop()
        lifecycle.updateRecord { $0.manuallyStopped = true }
        stop.transferToRemoval(saved, waitingFor: dependents)
    }

    /// Once ownership transfers, neither disk deletion nor network I/O
    /// requires the VM controller to survive.
    package func retire(_ decision: CommittedRemoval, using permit: MutationPermit) throws {
        try mutations.require(permit)
        guard let record, guest == nil, !stopIntent.needsWrite,
            pendingDecision?.transaction == nil || pendingDecision?.transaction == decision.transaction
        else { throw Problem("Removal owner still active: \(owner.service)") }
        _ = try decision.key(for: owner, matching: record.id)
        try launches.requireAbsent(record.id)
        lifecycle.markDeletion()
        try lifecycle.beginRemoval()
        try lifecycle.removed()
        stop.finish()

        cancelReleaseTimer()
        network.binding = nil
        network.cleanup = .clear
        network.lease = nil
        network.unobserved = nil
        machine = nil
        lastExit = nil
        restart.clear()
        activation = nil
        pendingDecision = nil
        failure = nil
    }

    package var pendingLogOwner: ContainerID? {
        get throws {
            guard guest == nil, !removing, pendingDecision == nil, let record,
                try files.logsPending(record.id)
            else { return nil }
            return record.id
        }
    }

    func diskRepair(for id: ContainerID, using permit: MutationPermit) throws -> DiskRepair? {
        try mutations.require(permit)
        guard let record, record.id == id, guest == nil, pendingDecision == nil else { return nil }
        if removing {
            guard lease == nil, !releasePending else { throw Problem("Allocation retirement pending") }
            try lifecycle.beginRemoval()
            return .retire(record, files)
        }
        guard try files.logsPending(id) else { return nil }
        try files.checkAdmission(stopped: id)
        return .logs(id, files)
    }

    func confirmDiskRepair(
        _ id: ContainerID,
        progress: StorageLifecycle.Progress?,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        guard record?.id == id, guest == nil else { throw Problem("Disk repair owner changed") }
        if let progress { try acceptRemoval(progress, creation: false) } else { try resumeWithdrawal() }
    }

    private func acceptRemoval(_ progress: StorageLifecycle.Progress, creation: Bool) throws {
        lastExit = nil
        machine = nil
        restart.clear()
        if creation {
            lifecycle.discardCreation()
            try activation?.rolledBack()
        } else {
            try lifecycle.removed()
        }
        activation = nil
        failure = nil
        try progress.verifyRemoval()
    }

}


extension Controller {
    func noteAllocationFailure(_ error: Error, using permit: MutationPermit) throws {
        try mutations.require(permit)
        failure = "Network cleanup pending: \(error)"
    }

    private struct ReleaseRetry: Equatable, Sendable {
        let pending: NetworkRelease
        let deadline: ContinuousClock.Instant
    }

    func scheduleRelease() {
        guard !closing, !launches.isClosed, let pending = savedRelease,
            let delay = pending.remainingDelay(at: clock.wallNow), releaseRetry?.pending != pending
        else { return }
        releaseRetry = ReleaseRetry(pending: pending, deadline: clock.now + delay)
    }

    func cancelReleaseTimer() {
        releaseRetry = nil
        exitRelease = nil
    }

    private func retryRelease(_ retry: ReleaseRetry, for id: ContainerID) async {
        let permit = await enter()
        defer { leave(permit) }
        guard !closing, !launches.isClosed, !Task.isCancelled, record?.id == id,
            releaseRetry == retry, retry.deadline <= clock.now
        else { return }
        releaseRetry = nil
        guard guest == nil, savedRelease == retry.pending else { return }

        do {
            try await allocationReturn(using: permit).apply(to: self, using: permit)
        } catch is OwnershipConflict {
            failure = "Network cleanup owner changed: \(owner.service)"
        } catch {
            // A failed observation or write leaves the previous budget intact.
            scheduleRelease()
        }
    }


}


extension Controller {
    @CaseKind
    enum LaunchDispatch: ~Copyable {
        case activation(TransactionID?)
        case retry(RestartPermit)
        case replacement(UUID)
    }

    private func launchReason(_ origin: borrowing LaunchDispatch, action: Action) throws -> LaunchReason {
        switch origin {
        case .activation(let request):
            switch launchOrigin {
            case .command:
                if let request { return .requested(request) }
                guard let activation else { throw Problem("Missing activation") }
                return action == .up ? .up(activation.transaction) : .start(activation.transaction)
            case .interruptedRestart(let request): return .requested(request)
            case .policy: return .policy
            }
        case .retry(let permit): return permit.reason
        case .replacement(let previous): return .replacement(previous)
        }
    }

    struct IndependentDemand: Sendable {
        enum Source: Equatable, Sendable {
            case retry(RestartTicket)
            case replacement(TransactionID, UUID)
        }
        let target: ContainerID
        let source: Source
        let command: (any CommandAuthority)?

        fileprivate init(target: ContainerID, source: Source, command: (any CommandAuthority)?) {
            self.target = target
            self.source = source
            self.command = command
        }
    }

    /// Rebuild the declaration at the effect boundary. A wakeup carries
    /// only the identity of the reason, never the old launch observation.
    func independentDeclaration(
        _ demand: IndependentDemand,
        using permit: MutationPermit
    ) throws -> VMDeclaration {
        try mutations.require(permit)
        guard let record, record.id == demand.target, guest == nil, stopIntent == .none,
            !record.manuallyStopped, !removing, !closing
        else { throw CancellationError() }
        try demand.command?.check()
        try verifyStorage()
        let history = try restart.checkedHistory(for: record.id)
        let reason: LaunchReason
        switch demand.source {
        case .retry(let ticket):
            guard case .preparing(ticket) = restart.schedule,
                policyDelivery == ticket, history.unconsumed?.generation == ticket.exit,
                try pendingRestart() == nil
            else { throw CancellationError() }
            reason = .retry(ticket)
        case .replacement(let transaction, let prior):
            try journal.checkWithdrawal(transaction, owner: owner)
            guard history.dispatched == prior, try pendingRestart() == .dispatched(prior)
            else { throw CancellationError() }
            reason = .replacement(prior)
        }
        return VMDeclaration(
            record: record,
            reason: reason,
            transaction: nil,
            command: demand.command,
            dependencies: [:],
            registration: nil
        )
    }

    struct VMDeclaration: Sendable {
        let record: Record
        let reason: LaunchReason
        let transaction: TransactionID?
        let command: (any CommandAuthority)?
        let dependencies: [String: DependencySource]
        let registration: CandidateWriter?

        fileprivate init(
            record: Record,
            reason: LaunchReason,
            transaction: TransactionID?,
            command: (any CommandAuthority)?,
            dependencies: [String: DependencySource],
            registration: CandidateWriter?
        ) {
            self.record = record
            self.reason = reason
            self.transaction = transaction
            self.command = command
            self.dependencies = dependencies
            self.registration = registration
        }
    }

    func verifyVMOwner(_ request: VMDeclaration, using permit: MutationPermit) throws {
        try mutations.require(permit)
        if case .retry(let ticket) = request.reason {
            guard case .preparing(ticket) = restart.schedule else { throw CancellationError() }
        }
        try request.command?.check()
        try checkLaunch()
        guard guest == nil, record == request.record,
            request.transaction == nil || activation?.transaction == request.transaction
        else { throw Problem("VM owner changed during preparation") }
    }

    func launchDisk(_ request: VMDeclaration, using permit: MutationPermit) throws -> any DiskStore {
        try verifyVMOwner(request, using: permit)
        return files
    }

    func dispatchVM(
        _ request: VMDeclaration,
        allocation lease: Lease,
        using slot: MutationPermit
    ) async throws {
        try verifyVMOwner(request, using: slot)
        let record = request.record
        let command = request.command
        let reason = request.reason
        guard self.lease == lease, let directory = try files.availableDirectory(for: record) else {
            throw Problem("Launch owner changed while waiting for disk")
        }
        let connection = NetworkBinding(lease)
        guard let machine, machine.container == record.id else { throw Problem("Missing VM runtime") }
        guard let membership = try files.membership() else { throw Problem("Missing project membership") }
        let dependencies: LaunchDependencies
        switch reason {
        case .retry, .replacement:
            dependencies = lastDependencies ?? LaunchDependencies(record.boot.spec.dependsOn, in: membership)
        default:
            dependencies =
                restoring?.dependencies ?? LaunchDependencies(record.boot.spec.dependsOn, in: membership)
        }
        let input = LaunchInput(
            owner: owner,
            record: record,
            reason: reason,
            transaction: activation?.transaction,
            membership: membership,
            dependencies: dependencies,
            lease: lease,
            history: try restart.historyForLaunch(reason),
            demand: try pendingRestart(),
            stopping: closing || stopIntent != .none,
            occupied: hasGuest || restart.pendingExit != nil
                || Lifecycle.reduce(runtimeState, .starting) == nil,
            disk: lifecycle.storage.record?.id,
            deadline: command?.deadline
        )
        let reservation = try restart.reserve(
            input,
            sources: request.dependencies,
            registration: request.registration,
            attempt: connection.id,
            scope: launches,
            clock: clock,
            command: command
        )
        // Only a durable VM reservation consumes a restoration attempt.
        if let restoring { _ = restoration.consume(restoring, for: record.id) }
        let admission = reservation.admission
        let delivery = reservation.delivery
        defer {
            if let restored = delivery.closeIfUnsent() {
                restart.reconcileNonDelivery(restored)
            }
        }
        let permit = try lifecycle.reserve(connection.id)
        let dispatch = try lifecycle.dispatch(permit, with: reservation)
        let independent = request.transaction == nil
        var next: Activation
        do {
            if independent {
                next = Activation(
                    LaunchPublication(BatchPublication(transaction: TransactionID(), project: publications))
                )
            } else if let activation {
                next = activation
            } else {
                throw Problem("Missing launch authority")
            }
            try next.publication.bind(availability)
            try next.enroll(
                owner,
                generation: dispatch.generation,
                admission: admission,
                connected: !record.boot.spec.networks.isEmpty
            )
        } catch {
            try lifecycle.cancelBeforeDelivery(dispatch.generation)
            throw error
        }
        if launchOrigin == .policy { next.restoredHistory = restart.history }
        activation = next
        lastDependencies = dependencies
        network.binding = connection
        let result = try await machine.launch(
            dispatch,
            directory: LaunchDirectory { [files] in
                guard let current = try files.inspect().record, current.id == record.id,
                    current.boot == record.boot, try files.directory(for: current) == directory
                else { throw Problem("Disk changed during guest launch") }
                return directory
            },
            binding: connection,
            publication: next.publication,
            acceptRemoval: { [weak self] generation, group, blockers in
                await self?.acceptRemovalFailure(generation, group: group, waitingFor: blockers)
            }
        )
        let events: AsyncStream<RuntimeEvent>
        switch result {
        case .absent(let receipt, let error):
            try lifecycle.failedLaunch(receipt)
            retireUnpublished(.retired(receipt))
            throw error
        case .blocked(let session, let error):
            try lifecycle.retainIncomplete(session)
            throw error
        case .running(let session, let stream):
            try lifecycle.accept(session)
            events = stream
        }

        // Take custody first. A failed recheck can leave a live VM that
        // still needs retirement, even when the caller has been cancelled.
        do {
            try checkLaunch()
            try launches.validateReply(admission, for: owner, in: files.membership(), command: command)
        } catch {
            try await stopGuest()
            throw error
        }

        restart.started(at: clock.now)
        launchWait = nil
        lastExit = nil

        Task { [weak self] in
            for await event in events { await self?.finished(event) }
        }

        if independent, let activation {
            do {
                try await publishIndependent(activation, command: command)
            } catch {
                if retainedIndependentExit != nil || exitInFlight {
                    failure = String(describing: error)
                    return
                }
                if guest != nil { try await stopGuest() }
                throw error
            }
        }
    }

    /// A natural exit that won the publication race belongs to the monitor.
    /// Converting it to a manual stop would suppress the remaining policy.
    private var exitInFlight: Bool {
        guard let session = guest, session.generation == activation?.generation else { return false }
        switch session.observation.current {
        case .retiring, .absent: return true
        case .unconfirmed, .running, .stopping: return false
        }
    }

    /// A durable exit and exposure of that generation are separate facts.
    /// This owner survives a failed post-exit publication even without a
    /// project transaction or another running VM.
    private var retainedIndependentExit: Activation? {
        guard let activation, activation.independent,
            activation.publication.outcome == .pending,
            let generation = activation.generation,
            generation.container == record?.id, guest == nil, !removing,
            generation.attempt == (restart.pendingExit?.generation ?? restart.history.lastExit?.generation)
        else { return nil }
        return activation
    }

    private var unpublishedExit: Activation? {
        guard restart.pendingExit == nil, stopIntent == .none else { return nil }
        // A stop revokes the next launch. It does not own or discard the
        // output of an already retired generation.
        switch runtimeState {
        case .exited: return retainedIndependentExit
        case .stopped where record?.manuallyStopped == true: return retainedIndependentExit
        default: return nil
        }
    }

    private func publishSavedExit() async throws {
        guard let pending = unpublishedExit, !closing, !launches.isClosed else { return }
        try await publishIndependent(pending)
        if canRetry { _ = restart.confirmed(at: clock.now) }
    }

    private func publishIndependent(
        _ launch: Activation,
        command: (any CommandAuthority)? = nil
    ) async throws {
        let proof = try await independentEvidence(for: launch, observed: nil)
        guard let admission = launch.admission else { throw Problem("Missing launch admission") }
        try launches.validateIndependentPublication(
            proof,
            admission: admission,
            in: files.membership(),
            command: command
        )
        if activation?.phase == .staged { try activation?.commit() }
        try launch.publication.batch.publishIndependent(proof)
    }

    private func stopGuest() async throws {
        let vm = try lifecycle.beginStop()
        let receipt = try await vm.retire()
        try acceptRetirement(receipt)
        if restart.pendingExit != nil, pendingDecision?.undecided != true {
            try commitObservedExit(suppressRetry: true)
        }
    }


    package var needsExitReview: Bool {
        policyDelivery != nil || (runtimeState == .running && guest?.observation.result != nil)
    }

    private func finished(_ event: RuntimeEvent) async {
        let permit = await enter()
        defer { leave(permit) }
        await consumeRuntimeEvent(event)
    }

    /// A failed VM is not ordinarily restartable. Only the runtime that
    /// retained a natural exit can retry retirement of this generation.
    private func resumeExitRetirement(_ session: RuntimeSession, using permit: MutationPermit) async throws {
        try mutations.require(permit)
        guard let activation, activation.generation == session.generation,
            case .retiring = session.observation.current, stopIntent == .none,
            record?.id == session.generation.container, record?.manuallyStopped == false, !removing
        else { return }
        switch activation.phase {
        case .staged where activation.independent, .committed where activation.independent, .published:
            guard pendingDecision == nil else { return }
        case .committed:
            guard pendingDecision?.transaction == activation.transaction,
                try journal.activationDecision(activation.transaction) == .committed
            else { return }
        default: return
        }
        let receipt = try await session.retire()
        try await consumeExit(receipt)
    }

    private func consumeRuntimeEvent(_ event: RuntimeEvent) async {
        guard !closing, let session = guest, session.generation.container == record?.id,
            runtimeState == .running, session.generation == activation?.generation
        else { return }

        do {
            switch event {
            case .blocked(let owner, let error):
                guard owner == session.generation else { return }
                throw error
            case .exited(let receipt):
                guard receipt.generation == session.generation else { return }
                // Runtime retains the receipt for the decision owner. An
                // unpublished exit cannot create a retry or release a lease.
                if let activation, !activation.independent, pendingDecision == nil,
                    activation.phase == .staged || activation.phase == .committed
                {
                    return
                }
                try await consumeExit(receipt)
                // The last policy attempt may exit after its running evidence
                // was collected. Its durable exit must wake publication even
                // when no retry timer remains.
                try await publishSavedExit()
            }
        } catch {
            if restart.pendingExit != nil || retainedIndependentExit != nil {
                failure = String(describing: error)
            } else {
                fail(error)
            }
        }
    }

    private func retireUnpublished(_ evidence: Activation.Absence) {
        guard guest == nil, pendingDecision == nil,
            activation?.withdrawIfUnpublished(evidence) == true
        else { return }
        activation = nil
    }

    /// The stop caller may win the controller slot while Runtime is already
    /// retiring a naturally exited VM. Both paths consume the same receipt.
    private func acceptRetirement(_ receipt: StoppedVM, natural: Bool = false) throws {
        try lifecycle.retire(receipt, exited: natural)
        // A withdrawn provisional disk never acquired the right to write
        // restart history. Its transaction owns the rollback, including logs.
        guard let exit = receipt.exit, activation?.phase != .reverting else {
            retireUnpublished(.retired(receipt))
            return
        }
        guard receipt.generation == activation?.generation, exit.generation == receipt.generation.attempt
        else { throw Problem("Exit owner changed") }
        try restart.receive(exit, for: receipt.generation.container)
        if !natural, pendingDecision == nil {
            _ = activation?.withdrawIfUnpublished(.retired(receipt))
        }
        lastExit = exit.code
        if let error = exit.error { failure = "Exit status unknown: \(error)" }
    }

    private func consumeExit(_ receipt: StoppedVM) async throws {
        try acceptRetirement(receipt, natural: true)
        guard pendingDecision?.undecided != true else { return }
        try commitObservedExit()
    }


    private func commitObservedExit(suppressRetry: Bool = false) throws {
        guard let pending = restart.pendingExit else { return }
        guard let container = record?.id else { throw Problem("Exit owner disappeared") }
        let observed = VMGeneration(container: container, attempt: pending.generation)
        // Save the exit and choose the disposition in the same actor turn
        // that retired the VM. The allocation owner observes the exit separately.
        let permit = try mutations.current()
        let disposition = try saveExit(observed, using: permit, suppressRetry: suppressRetry)
        if case .returnAllocation(let generation) = disposition, let lease {
            if lease.links.isEmpty && !releasePending {
                // A zero-NIC VM only has a local binding. There is no networkd allocation to return.
                network.binding = nil
                network.lease = nil
            } else {
                exitRelease = ExitReconciliation(
                    source: .exit(generation),
                    allocation: lease.id,
                    deadline: clock.now
                )
            }
        }
    }

    private func saveExit(
        _ generation: VMGeneration,
        using permit: MutationPermit,
        suppressRetry: Bool
    ) throws -> ExitReconciliation.Disposition {
        try mutations.require(permit)
        guard let exit = restart.pendingExit, let record, record.id == generation.container,
            exit.generation == generation.attempt, activation?.generation == generation,
            guest == nil, !removing
        else { throw Problem("Exit owner changed") }

        let suppress =
            suppressRetry || closing || launches.isClosed || stopIntent != .none || record.manuallyStopped
        let deadline: ContinuousClock.Instant?
        do {
            deadline = try restart.persistExit(suppressRetry: suppress, clock: clock)
        } catch {
            scheduleExitWrite()
            throw error
        }

        failure = exit.error.map { "Exit status unknown: \($0)" }
        // An exit write may have moved from the stop caller to a timer.
        // The retired generation, not the caller, owns its withdrawn gate.
        if activation?.publication.outcome == .rolledBack {
            activation = nil
            if record.manuallyStopped { try lifecycle.reconcile(lifecycle.storage) }
        }
        if runtimeState != .stopped { lifecycle.restoreExit() }
        guard !suppressRetry else { return .retained }
        guard let deadline, !suppress else { return .returnAllocation(generation) }
        scheduleRetry(at: deadline)
        return .retained
    }

    private func settleExitRelease(_ key: ExitReconciliation) async {
        let permit = await enter()
        defer { leave(permit) }
        guard exitRelease == key else { return }
        exitRelease = nil
        guard !closing, !launches.isClosed, !Task.isCancelled,
            key.matches(record, generation: activation?.generation, lease: lease),
            guest == nil, restart.pendingExit == nil, !restart.isScheduled, !removing
        else { return }
        await AllocationRelease.settleUnused(on: self, using: permit)
    }

    private func scheduleExitWrite() {
        // While a stop is unsaved its owner orders persistence. A separate
        // exit timer must not race the stop's admission or shutdown handoff.
        guard !stopIntent.needsWrite, !closing, !launches.isClosed else { return }
        restart.scheduleExitWrite(at: clock.now)
    }

    /// Rediscovery cannot adopt a different lease after a transfer or a
    /// service replacement. Leave execution and budget checks to the owner.
    package func reviewAllocation(_ key: AllocationKey) async throws {
        guard key.owner == owner, key.target == record?.id, let permit = claimIfAvailable() else { return }
        defer { leave(permit) }
        guard !closing, !launches.isClosed, !Task.isCancelled,
            guest == nil, !removing, pendingDecision == nil,
            policyDelivery == nil, try pendingRestart() == nil,
            let held = try networkStore.heldAllocation(key.target), key.matches(held)
        else { return }

        if let pending = savedRelease {
            guard pending.accepts(held) else { return }
            try await reviewRelease(pending, for: key.target, holding: held, using: permit)
            return
        }
        guard !restart.isScheduled, record?.manuallyStopped == true || stopIntent != .none else { return }
        let observed = try await network.networks.perform(.inspect)
        guard let record, record.id == key.target, !closing, guest == nil,
            try networkStore.heldAllocation(record.id) == held
        else { return }
        if observed.leases[owner] == nil {
            try confirmUnheldAllocation(in: observed)
            return
        }
        guard observed.bindings[owner] == nil, lease == nil || lease == held else { return }
        try NetworkCoordinator.verifyOwner(held, record: record, storage: networkStore, in: observed)
        network.lease = held
        network.unobserved = nil
        try retainForCleanup(held, using: permit)
    }

    /// A scheduled restart may need this release to finish. Its reservation
    /// is never a reason to suppress a read of an exhausted attempt.
    private func reviewRelease(
        _ release: NetworkRelease,
        for id: ContainerID,
        holding held: Lease? = nil,
        using permit: MutationPermit
    ) async throws {
        guard guest == nil, savedRelease == release,
            try networkStore.pendingNetworkRelease(id) == release
        else { return }
        if release.retryDelay != nil {
            if releaseRetry?.pending == release {
                publishDeadline()
            } else if !restart.isScheduled || release.transfer != nil {
                scheduleRelease()
            }
            return
        }

        let snapshot = try await network.networks.perform(.inspect)
        guard !closing, !Task.isCancelled, record?.id == id, savedRelease == release,
            try networkStore.pendingNetworkRelease(id) == release
        else { return }
        if let held, try networkStore.heldAllocation(id) != held { return }
        _ = try needsCleanup(release, observed: snapshot, using: permit)
    }

    /// An offline inventory leaves the same inactive owner responsible for
    /// observing the attachment and returning its lease when the peer recovers.
    private func resumeInactiveObservation(_ id: ContainerID, using permit: MutationPermit) async throws {
        guard needsNetworkObservation, restoration.target == nil,
            pendingDecision == nil, !restart.isScheduled, policyDelivery == nil,
            stopIntent == .none, try pendingRestart() == nil, !releasePending
        else { return }

        let observed = try await network.networks.perform(.inspect)
        guard !closing, !Task.isCancelled, record?.id == id, needsNetworkObservation,
            guest == nil, !removing, pendingDecision == nil, stopIntent == .none
        else { return }
        try await reconcileDetachedNetwork(observed, using: permit)
        let pending = try await inactiveReturn(
            afterDaemonRestart: false,
            interrupted: [],
            observed: observed,
            using: permit
        )
        try await pending?.apply(to: self, using: permit)
    }

    /// Rediscovery may restore a missing notification. Only the existing
    /// owner can consume a retry or dispatch a side effect.
    private func recoverPolicyDelivery(for id: ContainerID) async throws {
        guard let ticket = policyDelivery, ticket.container == id,
            await launches.resources.version(of: .policy(id, ticket.exit)) == nil,
            !launches.ownsPolicy(ticket.exit),
            policyDelivery == ticket, record?.id == id, !closing, stopIntent == .none
        else { return }

        let history = try restart.checkedHistory(for: id)
        let requested = try pendingRestart()
        policyDelivery = nil
        guard history.unconsumed?.generation == ticket.exit,
            requested == nil, restart.preparationFailed(ticket)
        else { return }
        scheduleRetry(at: clock.now)
    }

    package func rearmPendingWork(for id: ContainerID) async throws {
        guard !closing, !launches.isClosed, !Task.isCancelled, record?.id == id,
            let permit = claimIfAvailable()
        else { return }
        defer { leave(permit) }

        if let failed = unconfirmedExit {
            try await resumeExitRetirement(failed, using: permit)
        } else if let event = guest?.observation.result {
            await consumeRuntimeEvent(event)
        }
        guard guest == nil, !removing, pendingDecision?.undecided != true else { return }
        try await recoverPolicyDelivery(for: id)
        var stopFailure: Error?
        for work in workSources.pendingWork {
            switch work {
            case .restart(.saveExit(let generation)):
                if activation?.generation?.attempt == generation { scheduleExitWrite() }
            case .network(.release(let release?)):
                try await reviewRelease(release, for: id, using: permit)
            case .stop:
                if !stop.awaitingWriteResult {
                    do { try settleInactiveStop() } catch { stopFailure = error }
                }
            case .network(.release(nil)):
                if let lease, !restart.isScheduled {
                    try retainForCleanup(lease, using: permit)
                }
            case .network(.observe):
                try await resumeInactiveObservation(id, using: permit)
            case .publication(.confirm(let transaction)):
                if unpublishedExit?.transaction == transaction { try await publishSavedExit() }
            case .publication(.withdraw):
                continue
            }
        }
        if let stopFailure { throw stopFailure }
    }

    private func retryExitWrite(_ generation: UUID) async {
        let permit = await enter()
        defer { leave(permit) }
        guard !Task.isCancelled, !closing, restart.beginExitRetry(generation, at: clock.now) else { return }
        do {
            try commitObservedExit()
            try await publishSavedExit()
        } catch { failure = String(describing: error) }
    }

    private func restoreExit(_ exit: ExitSnapshot) {
        lifecycle.restoreExit()
        lastExit = exit.code
        restart.restoreBackoff(exit.backoff)
        if let retryAt = exit.retryAt, !closing, !launches.isClosed {
            scheduleRetry(at: retryAt)
        }
    }

    private func scheduleRetry(at deadline: ContinuousClock.Instant) {
        restart.arm(at: deadline)
    }

    package var restartDeadline: ContinuousClock.Instant? { restart.wakeup?.deadline }

    package func launchWaitDeadline(for id: ContainerID) -> ContinuousClock.Instant? {
        guard record?.id == id, launchWait?.target == id, !closing, stopIntent == .none else { return nil }
        return launchWait?.nextCheck
    }

    private var deadlines: ContainerDeadlines {
        ContainerDeadlines(
            launch: record.flatMap { launchWaitDeadline(for: $0.id) },
            exitReturn: exitRelease?.deadline,
            retryReturn: releaseRetry?.deadline,
            restart: restart.wakeup
        )
    }

    package var nextDeadline: ContinuousClock.Instant? { deadlines.next }

    private func publishDeadline() {
        guard !closing, let id = record?.id, let deadline = nextDeadline else { return }
        launches.notifyDeadline(owner, id: id, at: deadline)
    }

    private func reviewAllocationDeadline(for id: ContainerID) async {
        guard record?.id == id, !closing, !launches.isClosed else { return }
        switch deadlines.allocation(at: clock.now) {
        case .exit: if let exitRelease { await settleExitRelease(exitRelease) }
        case .retry: if let releaseRetry { await retryRelease(releaseRetry, for: id) }
        case nil: break
        }
    }

    /// The daemon must admit the returned request before a policy launch.
    package func reviewDeadlines(for id: ContainerID) async -> RestartTicket? {
        guard !closing, !Task.isCancelled, !launches.isClosed, record?.id == id else { return nil }
        if let due = launchWaitDeadline(for: id), due <= clock.now {
            // A fresh admission will recheck all conditions. Never spend a
            // restart or recreate a command solely because its timer fired.
            launchWait?.recheck(at: clock.now)
        }
        if deadlines.allocation(at: clock.now) != nil {
            let review = ResourceAction(.allocationDeadline(id, identity)) {
                await self.reviewAllocationDeadline(for: id)
            }
            try? await review.run(on: launches.resources)
        }

        guard !closing, !Task.isCancelled, !launches.isClosed, record?.id == id,
            let event = deadlines.restart(for: id, at: clock.now)
        else { return nil }
        switch event {
        case .save(let generation): await retryExitWrite(generation)
        case .prepare(let ticket): await resumePreparation(ticket)
        case .deliver(let ticket): return await readyForAdmission(ticket)
        }
        return nil
    }

    /// A pending publication is work for the old generation. Do not let
    /// its successor occupy the admission slot needed to finish that work.
    private func readyForAdmission(_ ticket: RestartTicket) async -> RestartTicket? {
        guard unpublishedExit != nil else { return ticket }
        let permit = await enter()
        defer { leave(permit) }
        guard canRetry, restart.due(ticket, at: clock.now) else { return nil }
        do {
            try await publishSavedExit()
        } catch {
            failure = String(describing: error)
            return nil
        }
        guard canRetry, unpublishedExit == nil, restart.due(ticket, at: clock.now) else { return nil }
        return ticket
    }


    package func acceptsNetworkRetry(_ ticket: RestartTicket) -> Bool {
        canRetry && restart.due(ticket, at: clock.now)
    }

    package func retireRetry(_ ticket: RestartTicket) async {
        let permit = await enter()
        defer { leave(permit) }
        if restart.due(ticket, at: clock.now) { restart.invalidate() }
    }

    package func deferNetworkRetry(_ ticket: RestartTicket) async {
        let permit = await enter()
        defer { leave(permit) }
        guard canRetry else { return }
        restart.postpone(ticket, at: clock.now)
        rearmPreparation(ticket)
    }

    private func rearmPreparation(_ ticket: RestartTicket) {
        guard canRetry, pendingDecision == nil, publication?.isPublished != false,
            restart.schedule.deferred == ticket
        else { return }
        do {
            try restart.schedulePreparation(ticket, using: clock)
        } catch {
            failure = String(describing: error)
        }
    }

    private func resumePreparation(_ ticket: RestartTicket) async {
        let permit = await enter()
        defer { leave(permit) }
        guard canRetry else { return }
        do { try restart.resumePreparation(ticket, using: clock) } catch {
            failure = String(describing: error)
        }
    }

    private var ownsRetry: Bool {
        !closing && !launches.isClosed && stopIntent == .none
            && state == .exited && !removing && record?.manuallyStopped == false
    }

    private var pendingPolicyExit: RestartHistory.Exit? {
        ownsRetry && restart.isScheduled ? restart.eligibleExit : nil
    }

    private var canRetry: Bool { ownsRetry && !Task.isCancelled }

    func retryObserved(
        _ ticket: RestartTicket,
        result: Result<Void, Error>,
        using permit: MutationPermit
    ) throws {
        try mutations.require(permit)
        guard policyDelivery == ticket else { return }
        policyDelivery = nil
        guard record?.id == ticket.container, !closing, stopIntent == .none else { return }
        switch result {
        case .success:
            if restart.pendingExit == nil, retainedIndependentExit == nil { failure = nil }
        case .failure(let error):
            if guest == nil, restart.preparationFailed(ticket) {
                lifecycle.restoreExit()
                if let expired = error as? ExpiredRetryAdmission, expired.ticket == ticket {
                    // No send took place. Reassess the still-due exit under a
                    // fresh grant without recording a preparation failure.
                    scheduleRetry(at: max(ticket.deadline, clock.now))
                } else if let wait = error as? LaunchWait, wait.reason == .retry(ticket),
                    case .retry(ticket.container, ticket.exit, let due) = wait.triggers[.deadline]
                {
                    launchWait = wait
                    scheduleRetry(at: due)
                } else {
                    rearmPreparation(ticket)
                }
                failure = String(describing: error)
            } else if record?.manuallyStopped == false && (guest == nil || runtimeState != .running) {
                fail(error)
            }
        }
    }

    func policyDemand(
        _ ticket: RestartTicket,
        command: any CommandAuthority,
        using permit: MutationPermit
    ) throws -> IndependentDemand? {
        try mutations.require(permit)
        try command.check()
        guard canRetry, let record, record.id == ticket.container else { return nil }
        guard restart.due(ticket, at: clock.now) else { return nil }

        let published = publication?.isPublished != false
        var awaitingDecision = pendingDecision != nil || unpublishedExit != nil
        do {
            // An existing lease still requires a verified reservation. Keep it
            // and the retry budget intact while that prerequisite is unavailable.
            _ = try networkStore.reservations(validating: [owner.service])
            if !published, case .dispatched(let attempt) = try pendingRestart(), attempt == ticket.exit {
                awaitingDecision = true
            }
        } catch {
            restart.postpone(ticket, at: clock.now)
            rearmPreparation(ticket)
            failure = String(describing: error)
            throw error
        }
        guard
            let permission = restart.authorize(
                ticket,
                at: clock.now,
                awaitingCommit: awaitingDecision,
                published: published
            )
        else { return nil }

        guard case .retry(let issued) = permission.reason, issued == ticket else {
            throw Problem("Restart authority changed")
        }
        policyDelivery = issued
        return IndependentDemand(target: ticket.container, source: .retry(issued), command: command)
    }

    private func invalidate(preservingRestoration: Bool = false) {
        policyDelivery = nil
        if !preservingRestoration {
            restoration.cancel()
            launchWait = nil
        }
        restart.invalidate()
    }


    private func fail(_ error: Error) {
        lifecycle.fail()
        failure = String(describing: error)
    }


    private func claimIfAvailable() -> MutationPermit? { mutations.claim() }

    /// Standalone callers have no daemon admission queue. Order their
    /// submissions independently of the physical owner's mutation slot.
    package func serializeSubmission(_ body: @Sendable () async throws -> Void) async rethrows {
        if submitting { await withCheckedContinuation { submissions.append($0) } }
        submitting = true
        defer {
            if submissions.isEmpty { submitting = false } else { submissions.removeFirst().resume() }
        }
        try await body()
    }

    private func enter() async -> MutationPermit {
        if let permit = mutations.claim() { return permit }
        return await withCheckedContinuation { mutations.enqueue($0) }
    }

    private func leave(_ permit: MutationPermit) {
        mutations.release(permit)
    }

    package func requireMutation(_ permit: MutationPermit) throws {
        try mutations.require(permit)
    }

    package func validate(_ work: Work) throws {
        try mutations.require(work.permit)
        guard work.controller === self, work.change.owner == owner, work.change.prior?.id == record?.id
        else { throw Problem("Stale controller plan: \(owner.service)") }
        if let record { _ = try launches.resident(record.id, ownedBy: identity) }
    }


    /// Acquire a stable order, reject duplicate ownership before taking any
    /// slot, and release every acquired slot on both success and failure.
    package static func withMutations<Value: Sendable>(
        _ controllers: [Controller],
        ifBusy: Value? = nil,
        perform: @Sendable (ControllerMutations) async throws -> Value
    ) async throws -> Value {
        let ordered = controllers.sorted {
            ($0.owner.project, $0.owner.service) < ($1.owner.project, $1.owner.service)
        }
        guard Set(ordered.map(\.owner)).count == ordered.count else {
            throw Problem("Duplicate controller owner")
        }

        var acquired = [(Controller, MutationPermit)]()
        for controller in ordered {
            if let ifBusy {
                guard let permit = await controller.claimIfAvailable() else {
                    for (member, permit) in acquired.reversed() { await member.leave(permit) }
                    return ifBusy
                }
                acquired.append((controller, permit))
            } else {
                acquired.append((controller, await controller.enter()))
            }
        }
        let slots = ControllerMutations(
            permits: Dictionary(uniqueKeysWithValues: acquired.map { ($0.0.owner, $0.1) })
        )
        let result: Result<Value, Error>
        do { result = .success(try await perform(slots)) } catch { result = .failure(error) }

        for (controller, permit) in acquired.reversed() { await controller.leave(permit) }
        return try result.get()
    }
}

package enum ActivationStatus: Sendable, Equatable {
    case absent, waitingForDisk, waitingForLog
    case prepared(ContainerID)
    case resident(ContainerID)
}
