import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// A stop admits a fixed group. Each member owns a VM observation and
/// an independent allocation observation. A failed VM cannot authorize
/// release of its lease or strand another member's stop.
struct StopReconciliation: Sendable {
    private let work: [StopTarget]
    private let saved: Result<SavedStops, Error>
    private var previouslyStopped = Set<Owner>()
    private var foreground = false

    static func interruptedRemoval(_ work: [Work], failure: RemovalIntakeFailure) async throws -> Self {
        var targets = [StopTarget]()
        for item in work {
            if await item.controller.inheritFailedRemoval(failure) {
                targets.append(StopTarget(item))
            }
        }
        guard !targets.isEmpty else { throw failure.cause }
        return Self(work: targets, saved: .failure(failure.cause))
    }

    /// A committed foreground group can lose its client before publication.
    /// Rebuild the pinned stop set before entering the publication barrier.
    static func admitForeground(
        _ confirmation: ConfirmedCommit,
        targets: [String: ContainerID],
        among controllers: [Controller]
    ) async throws -> StopReconciliation {
        guard !targets.isEmpty else { throw Problem("Empty foreground group") }
        let selected = controllers.filter { targets[$0.owner.service] != nil }
        guard let first = selected.first, selected.count == targets.count,
            selected.allSatisfy({ $0.owner.project == first.owner.project })
        else { throw Problem("Incomplete foreground stop group") }

        return try await Controller.withMutations(selected) { slots in
            guard try confirmation.foregroundTargets(in: first.owner.project) == targets else {
                throw Problem("Foreground ownership changed")
            }
            var members = [Work]()
            for member in selected {
                let snapshot = try await member.observe(for: .stop)
                guard let id = targets[member.owner.service], snapshot.prior?.id == id else {
                    throw Problem("Foreground target changed")
                }
                members.append(
                    Work(
                        controller: member,
                        change: try Change(.stop, current: snapshot),
                        permit: try slots.permit(for: member)
                    )
                )
            }
            return try Self.admit(members, resuming: true)
        }
    }

    /// An interrupt acquired the command head before waiting for the VM slot.
    /// A stale waiter must never acquire another head for the same request.
    static func resume(
        _ controllers: [Controller],
        saved: StopInterruption,
        command: CommandPermit
    ) async throws -> Self {
        var targets = [StopTarget]()
        for member in controllers {
            let snapshot = try await member.observe(for: .stop)
            guard let record = snapshot.prior,
                saved.includes(
                    member.identity,
                    owner: member.owner,
                    disk: record.id,
                    request: command.submission
                )
            else { throw Problem("Interrupted stop owner changed") }
            targets.append(StopTarget(member, record: record, command: command))
        }
        return Self(work: targets, saved: saved.result)
    }

    static func admit(
        _ work: [Work],
        including unavailable: VerifiedStops? = nil,
        command: (any CommandAuthority)? = nil,
        resuming: Bool = false
    ) throws -> Self {
        guard let first = work.first?.controller else { throw Problem("Missing stop targets") }
        let satisfied = Set(
            work.filter {
                resuming && $0.change.prior?.manuallyStopped == true && !$0.change.steps.contains(.stop)
            }.map(\.change.owner)
        )
        let targets = work.compactMap { item -> (Controller, Record)? in
            guard !satisfied.contains(item.change.owner), let record = item.change.prior else { return nil }
            return (item.controller, record)
        }
        func write(_ request: OperationRequest?) throws -> SavedStops {
            try StopSelection(targets, in: first.launches, including: unavailable, request: request).submit(
                to: first
            )
        }
        let saved = Swift.Result { try command?.recordStop(write) ?? write(nil) }
        if case .failure(let error as any StopRejection) = saved { throw error }
        return Self(
            work: work.map(StopTarget.init),
            saved: saved,
            previouslyStopped: satisfied,
            foreground: resuming
        )
    }

    func participants(on queue: ResourceQueue) -> [StopMember] {
        let group = (try? saved.get().group) ?? TransactionID()
        let groupOrder = foreground ? work.map(\.controller.identity) : []
        return work.map { item in
            let owner = item.controller.owner
            let dependents = work.compactMap { other -> Controller? in
                guard other.record?.boot.spec.dependsOn.contains(owner.service) == true else {
                    return nil
                }
                return other.controller
            }
            return StopMember(
                group: group,
                item: item,
                saved: saved,
                resumed: previouslyStopped.contains(owner),
                queue: queue,
                dependents: dependents,
                delivery: foreground ? .foreground(groupOrder) : .command
            )
        }
    }

    func enqueue(on queue: ResourceQueue, notice: ResourceNotice? = nil) async throws -> StopReceipts {
        let members = participants(on: queue)
        let stops = try await queue.submitGroup(
            members.map { ($0.key, $0) },
            cancellation: CancellationFence(),
            notice: nil
        )
        let returns = zip(members, stops).map { StopReturn(member: $0, evidence: $1) }
        let receipts = try await queue.submitGroup(
            returns.map { ($0.key, $0) },
            cancellation: CancellationFence(),
            notice: notice
        )
        return StopReceipts(names: members.map(\.owner.service), receipts: receipts)
    }

    func converge() async throws -> [ContainerStatus] {
        guard let first = work.first else { return [] }
        let reports = try await enqueue(on: first.controller.launches.resources)
        for receipt in reports.receipts { _ = try? await receipt.value() }
        guard let outcome = await reports.read() else { throw Problem("Missing stop receipts") }
        return try outcome.get()
    }
}


/// Admission retains only a stop target. The VM slot and the current state
/// are obtained together for each delivery, never held across a sibling wait.
struct StopTarget: Sendable {
    let controller: Controller
    let record: Record?
    let command: (any CommandAuthority)?
    let waits: ClaimWaits
    let interrupt: SavedStops?

    init(_ work: Work) {
        controller = work.controller
        record = work.change.prior
        command = work.command
        waits = ClaimWaits()
        interrupt = nil
    }

    init(_ member: Controller, record: Record, command: CommandPermit) {
        controller = member
        self.record = record
        self.command = command
        waits = command.waits
        interrupt = command.interruptedStop?.receipt
    }

    func borrow<T: Sendable>(_ body: @Sendable (Work) async throws -> T) async throws -> T {
        try await Controller.withMutations([controller]) { slots in
            let current = try await controller.observe(for: .stop)
            guard current.prior?.id == record?.id else { throw Problem("Stop target changed") }
            if let saved = interrupt, let record,
                let group = try controller.pendingStop(for: record), group != saved.group
            {
                throw Problem("Interrupted stop superseded")
            }

            let work = try Work(
                controller: controller,
                change: Change(.stop, current: current),
                permit: slots.permit(for: controller),
                command: command
            )
            return try await body(work)
        }
    }
}

/// The same physical stop order applies to normal admission and to a
/// removal whose stop could not be saved. Queue completion alone is not absence.
extension StopBlockers {
    func stop(_ work: Work, after saved: Result<SavedStops, Error>, resumed: Bool = false) async throws {
        let names = names
        if !names.isEmpty {
            if !resumed {
                try await work.controller.retainStop(saved, waitingFor: self, using: work.permit)
            }
            let detail = "Waiting for \(names.joined(separator: ", ")) to stop"
            if case .failure(let error) = saved { throw Problem("\(error). \(detail)") }
            throw Problem(detail)
        }
        if !resumed { try await work.controller.completeStop(saved, using: work.permit) }
    }
}


struct StopMember: ResourceReconciliation {
    let group: TransactionID
    let item: StopTarget
    let saved: Swift.Result<SavedStops, Error>
    let resumed: Bool
    let queue: ResourceQueue
    let dependents: [Controller]
    enum Delivery: Sendable {
        case command
        case foreground([UUID])
        case review(NetworkEpoch?)

        var chargesReturn: Bool {
            switch self {
            case .command: false
            case .foreground, .review: true
            }
        }
    }

    let delivery: Delivery

    var foreground: [UUID] {
        if case .foreground(let group) = delivery { return group }
        return []
    }

    private(set) var absence: StopObservation?

    var owner: Owner { item.controller.owner }
    var key: ResourceQueue.Key { .stopVM(group, item.controller.identity) }

    func nextProposal() -> Owner? { absence == nil ? owner : nil }

    func waiting(for proposal: Owner) async -> [ResourceQueue.Version] {
        var inputs = [ResourceQueue.Version]()
        for dependent in dependents {
            if let version = await queue.version(of: .stopVM(group, dependent.identity)),
                await dependent.hasGuest
            {
                inputs.append(version)
            }
        }
        return inputs
    }

    mutating func apply(_ proposal: Owner) async throws {
        guard proposal == nextProposal() else { throw Problem("Stale stop delivery") }
        let delivery = delivery
        let session: NetworkEpoch? = if case .review(let epoch) = delivery { epoch } else { nil }
        let group = group
        try await item.waits.wait(for: owner.service)
        let saved = saved
        let resumed = resumed
        let accepted = delivery.chargesReturn ? nil : try? saved.get()
        let dependents = dependents
        absence = try await item.borrow { work in
            try await work.controller.validate(work)
            if case .review = delivery {
                guard let id = work.change.prior?.id,
                    let current = try await work.controller.pendingStopReview(for: id),
                    current.group == (try saved.get()).group
                else { throw Problem("Stop review superseded") }
            }
            let observed: Bool
            if let accepted {
                observed = try await work.controller.observedStop(accepted, for: work)
            } else {
                observed = false
            }
            if !observed {
                try await StopBlockers(dependents).stop(work, after: saved, resumed: resumed)
            }

            if await work.controller.needsNetworkObservation {
                return .unobserved(group, work.command?.stopObservation ?? session, accepted)
            }
            return .observed(
                try await work.controller.stoppedAllocation(
                    using: work.permit,
                    accepted: accepted
                )
            )
        }
    }

    func resolve() throws -> StopObservation {
        guard let absence else { throw Problem("Missing VM absence observation") }
        return absence
    }
}


/// The allocation owner rechecks the original observation under a new
/// slot. The stop observer cannot send a network request.
enum StopObservation: Sendable {
    case observed(AllocationRelease)
    case unobserved(TransactionID, NetworkEpoch?, SavedStops?)

    func settle(_ item: StopTarget) async throws -> ContainerStatus {
        try await item.borrow { work in
            let release: AllocationRelease
            switch self {
            case .observed(let claim):
                release = claim
            case .unobserved(let group, let epoch, let accepted):
                guard let record = work.change.prior,
                    try item.controller.pendingStop(for: record) == group
                else { throw Problem("Superseded stop observation") }
                release = try await work.controller.stoppedAllocation(
                    using: work.permit,
                    epoch: epoch,
                    accepted: accepted
                )
            }
            return try await release.settleStop(work)
        }
    }
}


struct StopReturn: ResourceReconciliation {
    let member: StopMember
    let evidence: ResourceResult<StopObservation>
    private(set) var status: ContainerStatus?

    var key: ResourceQueue.Key { .stop(member.group, member.item.controller.identity) }
    func nextProposal() -> Owner? { status == nil ? member.owner : nil }

    func waiting(for proposal: Owner) async -> [ResourceQueue.Version] {
        var waiting = await member.queue.pending([evidence])
        var preceding = true
        for id in member.foreground {
            if id == member.item.controller.identity { preceding = false }
            if let version = await member.queue.version(of: .stopVM(member.group, id)) {
                waiting.append(version)
            }
            if preceding, let version = await member.queue.version(of: .stop(member.group, id)) {
                waiting.append(version)
            }
        }
        return waiting
    }

    mutating func apply(_ proposal: Owner) async throws {
        guard nextProposal() == proposal, let receipt = await evidence.observation() else {
            throw Problem("Missing stop observation")
        }
        status = try await receipt.get().settle(member.item)
    }

    func resolve() throws -> ContainerStatus {
        guard let status else { throw Problem("Missing return receipt") }
        return status
    }
}


extension Daemon {
    /// A lost or failed delivery leaves the original stop group in SQLite.
    /// Rediscover only its unconfirmed owners. A new VM on a superseded
    /// member is neither a target nor a prerequisite of this delivery.
    func reviewStop(_ member: Controller, id: ContainerID, in workspace: Workspace) async throws {
        let owner = member.owner
        let needsWrite = await member.needsLiveStopReview
        let pending = needsWrite ? nil : try await member.pendingStopReview(for: id)
        guard needsWrite || pending != nil else { return }

        // Availability before an await is not a claim. Keep this member's
        // slot until both the VM observation and its return have settled.
        let claim = Resource.observing(owner)
        guard serving, workspaces[owner.project] === workspace else { return }
        guard admission.claim([claim], action: nil) else {
            waitingReviews.insert(.container(owner, id))
            return
        }
        defer { leave(claim) }

        let saved: SavedStops
        if let pending {
            saved = pending
        } else {
            guard try await member.restoreLiveStop(for: id) != nil,
                let current = try await member.pendingStopReview(for: id)
            else { return }
            saved = current
        }

        var dependents = [Controller]()
        for peer in await workspace.targets([]) where peer !== member {
            guard let target = await peer.containerID, saved.members.contains(target),
                await peer.savedBoot?.spec.dependsOn.contains(member.owner.service) == true
            else { continue }
            dependents.append(peer)
        }
        let name = member.owner.project
        let observe = await member.needsNetworkObservation
        if observe {
            let scope: RecoveryScope = needsNetworkReset ? .home : .projects([name])
            guard admission.beginRecovery(scope, holding: [claim]) else { return }
        }
        defer { if observe { finishRecovery() } }
        let epoch = observe ? try await NetworkEpoch(observeNetwork(holding: [claim])) : nil
        guard serving, workspaces[name] === workspace else { return }
        let participant = try await Controller.withMutations([member]) { slots in
            let snapshot = try await member.observe(for: .stop)
            guard snapshot.prior?.id == id else { throw Problem("Stop owner changed") }
            return try StopTarget(
                Work(
                    controller: member,
                    change: Change(.stop, current: snapshot),
                    permit: slots.permit(for: member)
                )
            )
        }
        let retry = StopMember(
            group: saved.group,
            item: participant,
            saved: .success(saved),
            resumed: false,
            queue: launches.resources,
            dependents: dependents,
            delivery: .review(epoch)
        )
        let evidence = try await launches.resources.submit(retry, as: retry.key)
        let release = StopReturn(member: retry, evidence: evidence)
        _ = try await release.converge(on: launches.resources, as: release.key)
    }
}


struct StopReceipts: Sendable {
    let names: [String]
    let receipts: [ResourceResult<ContainerStatus>]

    func read() async -> Result<[ContainerStatus], Error>? {
        var results = ServiceResults()
        for (name, receipt) in zip(names, receipts) {
            guard let observed = await receipt.observation() else { return nil }
            switch observed {
            case .success(let status): results.succeeded.append(status)
            case .failure(let failure):
                if names.count == 1 { return .failure(failure) }
                results.record(failure, for: name)
            }
        }
        return Result { try results.result() }
    }
}
