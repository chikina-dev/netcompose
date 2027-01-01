import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import Session

/// A release is a wakeup, not a mutation grant. The receiver still checks
/// the stop group, the pinned disk and the live VM after being woken.
struct ClaimWaits: Sendable {
    private var inputs = [String: [AsyncStream<Void>]]()

    mutating func add(_ input: AsyncStream<Void>, for name: String) {
        inputs[name, default: []].append(input)
    }

    func wait(for name: String) async throws {
        for signal in inputs[name] ?? [] {
            for await _ in signal {}
            try Task.checkCancellation()
        }
    }
}

/// All resources for one request are granted in a single daemon turn.
/// A later request can bypass a waiter only if their claims are disjoint.
struct Admission {
    private struct Waiter {
        let id: UUID
        let operation: OperationScope?
        let resources: [Resource]
        let action: Action?
        let repair: Daemon.RecoveryScope?
        let continuation: CheckedContinuation<Bool, Never>

        func conflicts(with resources: [Resource], repairing scope: Daemon.RecoveryScope?) -> Bool {
            if let repair, scope != nil || !repair.isAvailable(resources) { return true }
            if scope?.isAvailable(self.resources) == false { return true }
            return self.resources.contains { prior in resources.contains { prior.conflicts(with: $0) } }
        }
    }

    private var operations = [OperationID: OperationScope]()

    mutating func register(
        _ enrollment: Enrollment,
        observer: AsyncStream<UUID>.Continuation? = nil,
        id: OperationID = OperationID()
    ) -> OperationScope {
        let scope = register(enrollment.command, ticket: enrollment.ticket, at: enrollment.instant, id: id)
        scope.watch(observer)
        return scope
    }

    mutating func register(
        _ command: CommandPreparation?,
        ticket: ProjectTicket?,
        at now: ContinuousClock.Instant,
        id: OperationID = OperationID()
    ) -> OperationScope {
        let scope = OperationScope(id: id, command: command, ticket: ticket, now: now)
        if closed { scope.revoke() }
        operations[id] = scope
        return scope
    }

    func watch(_ id: UUID, observer: AsyncStream<UUID>.Continuation?) {
        operations[OperationID(id)]?.watch(observer)
    }

    func ownsStop(_ id: UUID) -> Bool {
        operations[OperationID(id)]?.command?.action == .stop
    }

    func hasRestart(in project: String, targets: Set<String>) -> Bool {
        operations.values.contains {
            $0.command?.action == .restart && $0.phase != .revoked && $0.overlaps(project, targets: targets)
        }
    }

    func blocksRetry(_ owner: Owner) -> Bool {
        operations.values.contains { scope in
            guard let command = scope.command, command.includes(owner),
                !scope.completed.contains(owner.service),
                scope.phase != .revoked
            else { return false }
            return command.action == .stop || command.action == .down || command.action == .restart
        }
    }

    mutating func finish(_ scope: OperationScope) {
        scope.finish()
        operations[scope.id] = nil
    }

    mutating func stop(
        in project: String,
        targets: Set<String>,
        queuedOnly: Bool = false,
        owners: [String: Controller.AttachedOwner]? = nil
    ) -> Set<OperationID> {
        var revoked = Set<OperationID>()
        for scope in operations.values where scope.overlaps(project, targets: targets) {
            guard let action = scope.command?.action, [.up, .start, .restart].contains(action) else {
                continue
            }
            if queuedOnly && (scope.phase == .executing || scope.registered) { continue }
            let affected =
                owners.map { pinned in
                    targets.filter { name in
                        guard let expected = pinned[name] else { return false }
                        return scope.membership?[name].id == expected.container
                    }
                } ?? targets
            if owners != nil && affected.isEmpty { continue }
            if scope.revoke(stopping: affected) { revoked.insert(scope.id) }
        }
        admitWaiting()
        resumeDrainIfIdle()
        return revoked
    }


    private var closed = false
    // The generation belongs to the grant, not to the resource name.
    // A late completion cannot free a newer holder of the same slot.
    struct Grant: Sendable {
        fileprivate let versions: [Resource: UUID]
        var resources: [Resource] { Array(versions.keys) }
    }

    private struct Slot {
        let version = UUID()
        let owner: OperationID?
    }

    struct Reservation: Sendable {
        let ticket: RequestTicket
        let grant: Grant
        let waits: ClaimWaits
        let interruption: (request: OperationRequest, receipt: StopInterruption)?

        fileprivate init(
            _ ticket: RequestTicket,
            grant: Grant,
            waits: ClaimWaits,
            interruption: (request: OperationRequest, receipt: StopInterruption)?
        ) {
            self.ticket = ticket
            self.grant = grant
            self.waits = waits
            self.interruption = interruption
        }
    }

    func reservation(
        for ticket: RequestTicket,
        holding resources: [Resource],
        waits: ClaimWaits,
        interruption: (request: OperationRequest, receipt: StopInterruption)?
    ) throws -> Reservation {
        let scope = ticket.operation
        let owned = generations.compactMap { $0.value.owner == scope.id ? $0.key : nil }
        guard !closed, operations[scope.id] === scope, Set(owned) == Set(resources) else {
            throw Problem("Resource reservation changed")
        }
        return try Reservation(
            ticket,
            grant: grant(for: resources),
            waits: waits,
            interruption: interruption
        )
    }

    private var generations = [Resource: Slot]()
    private var held: Set<Resource> { Set(generations.keys) }

    func grant(for resources: [Resource]) throws -> Grant {
        var versions = [Resource: UUID]()
        for resource in resources {
            guard let version = generations[resource]?.version,
                versions.updateValue(version, forKey: resource) == nil
            else { throw Problem("Missing or duplicate admission grant") }
        }
        return Grant(versions: versions)
    }

    mutating func finish(_ grant: Grant, owners: Set<Owner>? = nil) {
        let releasing = grant.versions.compactMap { resource, version -> Resource? in
            guard generations[resource]?.version == version else { return nil }
            if let owners {
                guard let name = resource.executionTarget, let project = resource.project,
                    owners.contains(Owner(project: project, service: name))
                else { return nil }
            }
            return resource
        }
        if !releasing.isEmpty { release(releasing) }
    }

    private var releaseObservers = [Resource: [AsyncStream<Void>.Continuation]]()
    private var waiting = [Waiter]()
    private var drainWaiters = [CheckedContinuation<Void, Never>]()
    private(set) var recoveryID: UUID?
    private(set) var recovery: Daemon.RecoveryScope? {
        didSet {
            if recovery == nil { recoveryID = nil } else if oldValue == nil { recoveryID = UUID() }
        }
    }
    private(set) var mutations = [Resource: Action]()

    var idle: Bool { held.isEmpty && waiting.isEmpty && recovery == nil }

    func contains(_ resource: Resource) -> Bool {
        conflicts([resource], with: held)
            || waiting.contains { $0.conflicts(with: [resource], repairing: nil) }
    }

    private func conflicts(_ claims: [Resource], with others: some Collection<Resource>) -> Bool {
        claims.contains { claim in others.contains(where: { claim.conflicts(with: $0) }) }
    }


    mutating func beginRecovery(_ scope: Daemon.RecoveryScope, holding own: [Resource] = []) -> Bool {
        guard !closed, recovery == nil, scope.isAvailable(held.subtracting(own)),
            waiting.allSatisfy({ !$0.conflicts(with: [], repairing: scope) })
        else { return false }
        recovery = scope
        return true
    }

    mutating func requireExclusiveAccess(holding own: [Resource]) throws {
        guard !closed, recovery != nil, held.subtracting(own).isEmpty else {
            throw Problem("Network recovery requires exclusive access")
        }
        recovery = .home
    }

    /// Convert the inventory lock into one grant per pinned service.
    /// A stop may have been admitted while classification was suspended.
    mutating func handOffInventory(_ owners: [Owner: RestorationAttempt]) throws -> Grant {
        let claims = owners.map { Resource.restoring($0.key, $0.value) }
        guard !closed, let recovery,
            owners.keys.allSatisfy({ recovery.contains($0.project) }),
            !conflicts(claims, with: held),
            Set(claims).count == claims.count
        else { throw Problem("Lost restoration ownership") }
        grant(claims, action: .start)
        return try grant(for: claims)
    }

    mutating func retainPool(_ batch: StartupInventory) throws {
        let plans = batch.pool
        guard case .home = recovery, batch.hasPool else { throw Problem("Missing inventory scope") }
        let names = Set(plans.map { $0.definition.name }).union(batch.deferred.keys)
        let ports = Set(plans.flatMap { $0.definition.services.values.flatMap { $0.ports.map(\.endpoint) } })
        let participants = Dictionary(
            uniqueKeysWithValues: plans.map {
                ($0.definition.name, Set($0.identities.keys))
            }
        )
        recovery = .projects(names, ports: batch.ports?.union(ports), participants: participants)
        admitWaiting()
    }

    mutating func finishRecovery() {
        recovery = nil
        admitWaiting()
        resumeDrainIfIdle()
    }

    /// A stop already accepted by the journal must not wait for the union
    /// of its targets' conflicts. Reserve all its names in this turn, but
    /// transfer each existing execution slot to its own successor separately.
    mutating func reserveStop(_ resources: [Resource], for operation: OperationScope) -> ClaimWaits? {
        guard !closed, operation.phase == .acceptedStop,
            resources.allSatisfy({ $0.executionTarget != nil }),
            resources.allSatisfy({ claim in
                held.allSatisfy { other in
                    if !claim.conflicts(with: other) { return true }
                    guard claim.project == other.project, claim != other else { return false }
                    switch mutations[other] {
                    case .start, .restart, .up, .stop: return true
                    default: return false
                    }
                }
            })
        else { return nil }

        var waits = ClaimWaits()
        for claim in resources {
            guard let name = claim.executionTarget else { continue }
            for prior in held where !prior.isRestoration && claim.conflicts(with: prior) {
                let (events, writer) = AsyncStream<Void>.makeStream()
                releaseObservers[prior, default: []].append(writer)
                waits.add(events, for: name)
            }
        }
        grant(resources, action: .stop, owner: operation.id)
        return waits
    }

    private func available(_ resources: [Resource], action: Action?) -> Bool {
        guard !closed else { return false }
        // A restoration may be awaiting networkd. A stop still acquires the
        // VM owner's slot and fences the old head before the reply returns.
        if action == .stop {
            return !conflicts(resources, with: held.filter { !$0.isRestoration })
        }
        return !conflicts(resources, with: held) && recovery?.isAvailable(resources) != false
    }

    mutating func claim(_ resources: [Resource], action: Action?, owner: OperationID? = nil) -> Bool {
        guard available(resources, action: action),
            !waiting.contains(where: {
                $0.conflicts(with: resources, repairing: nil) && (action != .stop || $0.repair == nil)
            })
        else { return false }
        grant(resources, action: action, owner: owner)
        return true
    }

    private mutating func grant(_ resources: [Resource], action: Action?, owner: OperationID? = nil) {
        for resource in resources {
            generations[resource] = Slot(owner: owner)
            if resource.project != nil { mutations[resource] = action }
        }
    }

    mutating func enqueue(
        _ resources: [Resource],
        action: Action?,
        id: UUID,
        operation: OperationScope?,
        repair: Daemon.RecoveryScope?,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        guard !closed, operation?.phase != .revoked else { return continuation.resume(returning: false) }
        operation?.waiting()
        waiting.append(
            Waiter(
                id: id,
                operation: operation,
                resources: resources,
                action: action,
                repair: repair,
                continuation: continuation
            )
        )
    }

    mutating func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
        admitWaiting()
        resumeDrainIfIdle()
    }

    mutating func release(_ resources: [Resource]) {
        for resource in resources {
            generations[resource] = nil
            for observer in releaseObservers.removeValue(forKey: resource) ?? [] { observer.finish() }
            mutations[resource] = nil
        }
        admitWaiting()
        resumeDrainIfIdle()
    }

    private mutating func admitWaiting() {
        var blocked = [Waiter]()
        for waiter in waiting {
            if waiter.operation?.phase == .revoked {
                waiter.continuation.resume(returning: false)
                continue
            }

            let queued = blocked.contains {
                (waiter.action != .stop || $0.repair == nil)
                    && $0.conflicts(with: waiter.resources, repairing: waiter.repair)
            }
            if queued {
                blocked.append(waiter)
            } else if let scope = waiter.repair {
                guard recovery == nil, scope.isAvailable(held) else {
                    blocked.append(waiter)
                    continue
                }
                recovery = scope
                waiter.continuation.resume(returning: true)
            } else if available(waiter.resources, action: waiter.action) {
                grant(waiter.resources, action: waiter.action, owner: waiter.operation?.id)
                waiter.continuation.resume(returning: true)
            } else {
                blocked.append(waiter)
            }
        }
        waiting = blocked
    }


    mutating func close() {
        closed = true
        for scope in operations.values { scope.revoke() }
        for waiter in waiting { waiter.continuation.resume(returning: false) }
        waiting.removeAll()
        resumeDrainIfIdle()
    }

    mutating func drain(_ continuation: CheckedContinuation<Void, Never>) {
        if idle { continuation.resume() } else { drainWaiters.append(continuation) }
    }

    private mutating func resumeDrainIfIdle() {
        guard idle else { return }
        for waiter in drainWaiters { waiter.resume() }
        drainWaiters.removeAll()
    }
}


extension Daemon {
    @discardableResult
    func enter(_ key: Resource, cancellable: Bool = false) async -> Bool {
        await enter([key], action: nil, cancellable: cancellable)
    }

    func enter(_ resources: [Resource], action: Action?, cancellable: Bool) async -> Bool {
        await acquire(resources, action: action, cancellable: cancellable, operation: nil, repair: nil)
    }

    /// Queue removal is only a wakeup. Observe the same deadline whether
    /// the timer fired first or the resource was released first.
    func enter(
        _ resources: [Resource],
        action: Action?,
        cancellable: Bool,
        operation: OperationScope,
        repair: RecoveryScope? = nil
    ) async throws {
        let granted = await acquire(
            resources,
            action: action,
            cancellable: cancellable,
            operation: operation,
            repair: repair
        )
        guard granted else {
            try operation.validate(at: clock.now)
            throw CancellationError()
        }
    }

    private func acquire(
        _ resources: [Resource],
        action: Action?,
        cancellable: Bool,
        operation: OperationScope?,
        repair: RecoveryScope?
    ) async -> Bool {
        guard !closing, !cancellable || !Task.isCancelled else { return false }
        if let operation, (try? operation.validate(at: clock.now)) == nil { return false }
        if let repair {
            if admission.beginRecovery(repair) { return true }
        } else if admission.claim(resources, action: action, owner: operation?.id) {
            return true
        }

        let id = UUID()
        let deadline = operation?.deadline ?? clock.now + .seconds(30)
        let timer =
            operation?.phase == .acceptedStop
            ? nil
            : Task { [clock] in
                do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                self.cancelWait(id)
            }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                admission.enqueue(
                    resources,
                    action: action,
                    id: id,
                    operation: operation,
                    repair: repair,
                    continuation: continuation
                )
            }
        } onCancel: {
            if cancellable { Task { await self.cancelWait(id) } }
        }
    }

    private func cancelWait(_ id: UUID) {
        admission.cancel(id)
        resumeBackgroundWork()
    }

    func relinquish(_ grant: Admission.Grant, owners: Set<Owner>? = nil) {
        admission.finish(grant, owners: owners)
        resumeBackgroundWork()
    }

    func leave(_ key: Resource) { leave([key]) }

    func leave(_ resources: [Resource]) {
        admission.release(resources)
        resumeBackgroundWork()
    }
}


package struct SharingKey: Equatable, Sendable {
    let project: String
    let action: Action
    let targets: Set<String>
    let arguments: Data?
    let generation: ProjectTicket.Generation?

    package var continuesWithoutClients: Bool { action == .up }

    init?(_ request: any CommandInput, ticket: ProjectTicket? = nil) {
        generation = ticket?.generation
        project = request.project
        targets = request.targets
        switch request.command {
        case .project(.stop, nil, _), .lifecycle(.stop, nil):
            action = .stop
            arguments = nil
        case .project(.start, nil, _), .lifecycle(.start, nil):
            action = .start
            arguments = nil
        case .up(_, _, false), .project(.up, _, _), .lifecycle(.up, _),
            .down, .project(.down, _, _), .lifecycle(.down, _):
            guard let mutation = request.command.mutation else { return nil }
            action = mutation
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let command: ServiceCommand
            switch request.command {
            case .project(let action, let specs, _): command = .project(action, specs, targets.sorted())
            case .up(let spec, _, let build):
                command = .up(spec, selected: targets.sorted(), build: build)
            case .down(_, let mode): command = .down(targets.sorted(), mode)
            default: command = request.command
            }
            guard let data = try? encoder.encode(command) else { return nil }
            arguments = data
        default: return nil
        }
    }

    package func overlaps(_ request: any CommandInput) -> Bool {
        project == request.project
            && (action == .up || action == .down || request.command.mutation == .up
                || request.command.mutation == .down || targets.isEmpty || request.targets.isEmpty
                || !targets.isDisjoint(with: request.targets))
    }
}
