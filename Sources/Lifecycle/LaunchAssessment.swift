import Domain
import Foundation
import NetworkAPI

enum LaunchCondition: CaseIterable, Sendable {
    case intent, membership, absence, dependencies, storage, network, deadline, budget
}

enum LaunchTrigger: Equatable, Sendable {
    case absent(ContainerID)
    case running([String: ContainerID])
    case retry(ContainerID, UUID, ContinuousClock.Instant)
}

enum LaunchVerdict: Equatable, Sendable {
    case satisfied
    case waiting(LaunchTrigger)
    case blocked
}

/// Aggregation has no launch identity and cannot authorize a reservation.
struct LaunchConditions: Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case ready, waiting, blocked }

    let results: [LaunchCondition: LaunchVerdict]
    let waiting: [LaunchCondition: LaunchTrigger]
    let blocked: Set<LaunchCondition>
    let nextCheck: ContinuousClock.Instant?

    init(
        at now: ContinuousClock.Instant,
        expiry: ContinuousClock.Instant?,
        evaluate: (LaunchCondition) -> LaunchVerdict
    ) {
        var results = [LaunchCondition: LaunchVerdict]()
        var waiting = [LaunchCondition: LaunchTrigger]()
        var blocked = Set<LaunchCondition>()

        for condition in LaunchCondition.allCases {
            let verdict = evaluate(condition)
            results[condition] = verdict
            switch verdict {
            case .satisfied: break
            case .waiting(let trigger): waiting[condition] = trigger
            case .blocked: blocked.insert(condition)
            }
        }

        self.results = results
        self.waiting = waiting
        self.blocked = blocked
        nextCheck = LaunchWait.earliest(waiting, expiry: expiry, after: now)
    }

    var outcome: Outcome {
        if !blocked.isEmpty { return .blocked }
        return waiting.isEmpty ? .ready : .waiting
    }
}


struct LaunchAssessment: Equatable, Sendable {
    private let conditions: LaunchConditions
    var results: [LaunchCondition: LaunchVerdict] { conditions.results }
    var waiting: [LaunchCondition: LaunchTrigger] { conditions.waiting }
    var blocked: Set<LaunchCondition> { conditions.blocked }
    var nextCheck: ContinuousClock.Instant? { conditions.nextCheck }

    let deferred: LaunchWait?

    init(_ input: LaunchInput, at now: ContinuousClock.Instant) {
        let conditions = LaunchConditions(at: now, expiry: input.deadline) {
            input.evaluate($0, at: now)
        }
        self.conditions = conditions

        guard conditions.outcome == .waiting else {
            deferred = nil
            return
        }
        deferred = LaunchWait(
            target: input.record.id,
            reason: input.reason,
            dependencies: input.dependencies,
            triggers: conditions.waiting,
            expiry: input.deadline,
            nextCheck: conditions.nextCheck
        )
    }

    var ready: Bool { conditions.outcome == .ready }

    func requireReady() throws {
        guard !ready else { return }
        let missing = LaunchCondition.allCases.filter { results[$0] != .satisfied }
        let reasons = missing.map { condition -> String in
            switch results[condition] {
            case .waiting(.absent(let id)): return "awaiting VM absence for \(id)"
            case .waiting(.running(let dependencies)):
                return "awaiting " + dependencies.keys.sorted().joined(separator: ", ")
            case .waiting(.retry(let id, let exit, _)): return "retry not due for \(id) after \(exit)"
            case .blocked: return "\(condition) rejected"
            case .satisfied, nil: return "\(condition) unverified"
            }
        }
        throw Problem("Launch prerequisites unavailable: " + reasons.joined(separator: ", "))
    }
}


/// A wakeup retains identities, never a previous readiness verdict or a VM
/// handle. Expiry is a reason to reread an accepted replacement, not to drop it.
struct LaunchWait: Error, Equatable, CustomStringConvertible {
    let target: ContainerID
    let reason: LaunchReason
    let project: ProjectID
    let dependencies: [String: ContainerID]
    let triggers: [LaunchCondition: LaunchTrigger]
    let expiry: ContinuousClock.Instant?
    private(set) var nextCheck: ContinuousClock.Instant?

    fileprivate init(
        target: ContainerID,
        reason: LaunchReason,
        dependencies: LaunchDependencies,
        triggers: [LaunchCondition: LaunchTrigger],
        expiry: ContinuousClock.Instant?,
        nextCheck: ContinuousClock.Instant?
    ) {
        self.target = target
        self.reason = reason
        project = dependencies.project
        self.dependencies = dependencies.targets
        self.triggers = triggers
        self.expiry = expiry
        self.nextCheck = nextCheck
    }

    /// Peer candidates can report a wait before the disk and NIC are ready.
    /// Capture only the observed prerequisite. No other condition is presumed.
    init(
        replacement: TransactionID,
        target: ContainerID,
        dependencies: LaunchDependencies,
        missing: [String],
        deadline: ContinuousClock.Instant?,
        now: ContinuousClock.Instant
    ) throws {
        let ids = dependencies.targets.filter { missing.contains($0.key) }
        guard !ids.isEmpty, ids.count == missing.count else { throw Problem("Missing dependency identity") }
        let triggers: [LaunchCondition: LaunchTrigger] = [.dependencies: .running(ids)]
        self.init(
            target: target,
            reason: .requested(replacement),
            dependencies: dependencies,
            triggers: triggers,
            expiry: deadline,
            nextCheck: Self.earliest(triggers, expiry: deadline, after: now)
        )
    }

    fileprivate static func earliest(
        _ triggers: [LaunchCondition: LaunchTrigger],
        expiry: ContinuousClock.Instant?,
        after now: ContinuousClock.Instant
    ) -> ContinuousClock.Instant? {
        guard !triggers.isEmpty else { return nil }
        var deadlines = triggers.values.compactMap { trigger -> ContinuousClock.Instant? in
            guard case .retry(_, _, let due) = trigger, due > now else { return nil }
            return due
        }
        if let expiry, now < expiry { deadlines.append(expiry) }
        return deadlines.min()
    }

    mutating func recheck(at now: ContinuousClock.Instant) {
        guard let due = nextCheck, due <= now else { return }
        nextCheck = Self.earliest(triggers, expiry: expiry, after: now)
    }

    var missing: [String] {
        guard case .running(let ids) = triggers[.dependencies] else { return [] }
        return ids.keys.sorted()
    }

    var description: String {
        missing.isEmpty ? "Launch pending for \(target)" : "Waiting for " + missing.joined(separator: ", ")
    }
}


/// The reason is fixed by the owner. A notification cannot change it.
enum LaunchReason: Equatable, Sendable {
    case start(TransactionID)
    case up(TransactionID)
    case requested(TransactionID)
    case policy
    case retry(RestartTicket)
    case replacement(UUID)

    var needsRunningDependencies: Bool {
        switch self {
        case .up, .requested: true
        case .start, .policy, .retry, .replacement: false
        }
    }
}

struct LaunchInput: Sendable {
    let owner: Owner
    let record: Record
    let reason: LaunchReason
    let transaction: TransactionID?
    var membership: ProjectMembership
    var dependencies: LaunchDependencies
    let lease: Lease
    var history: RestartHistory
    var demand: RestartIntent?
    let stopping: Bool
    let occupied: Bool
    let disk: ContainerID?
    let deadline: ContinuousClock.Instant?

    fileprivate func evaluate(_ condition: LaunchCondition, at now: ContinuousClock.Instant) -> LaunchVerdict
    {
        switch condition {
        case .intent:
            guard !stopping else { return .blocked }
            switch reason {
            case .start(let id), .up(let id):
                return transaction == id ? .satisfied : .blocked
            case .requested(let id):
                return demand == .requested(id) ? .satisfied : .blocked
            case .policy:
                guard record.manuallyStopped || history.eligibleExit(for: record.boot.spec.restart) == nil
                else { return .blocked }
                let allowed = record.boot.spec.restart.restoreAfterDaemonRestart(
                    manualStop: record.manuallyStopped
                )
                return demand == nil && allowed ? .satisfied : .blocked
            case .retry(let ticket):
                return demand == nil && !record.manuallyStopped && ticket.container == record.id
                    && history.unconsumed?.generation == ticket.exit ? .satisfied : .blocked
            case .replacement(let previous):
                guard demand == .dispatched(previous), !record.manuallyStopped,
                    history.dispatched == previous,
                    record.boot.spec.restart.shouldRetry(exit: nil, retries: history.attempts)
                else { return .blocked }
                return .satisfied
            }
        case .membership:
            guard owner.service == record.service else { return .blocked }
            switch membership[owner.service] {
            case .assigned(record.id): return record.pendingCreation == true ? .blocked : .satisfied
            case .reserved(let id, record.id):
                return record.pendingCreation == true && transaction == id ? .satisfied : .blocked
            default: return .blocked
            }
        case .absence:
            return occupied ? .waiting(.absent(record.id)) : .satisfied
        case .dependencies:
            return dependencies.evaluate(
                record.boot.spec.dependsOn,
                in: membership,
                creating: transaction,
                requireReady: reason.needsRunningDependencies
            )
        case .storage:
            return disk == record.id ? .satisfied : .blocked
        case .network:
            let requests = record.boot.spec.networks
            guard lease.owner == owner, lease.requests == requests, requests.count == lease.links.count,
                Set(lease.links.map(\.network)) == Set(requests.map(\.network.name))
            else { return .blocked }
            if requests.isEmpty { return .satisfied }
            guard let registration = lease.registration,
                registration.identity == .container(membership.id, record.id),
                registration.accepts(lease)
            else { return .blocked }
            return .satisfied
        case .deadline:
            if let deadline, now >= deadline { return .blocked }
            if case .retry(let retry) = reason, now < retry.deadline {
                return .waiting(.retry(retry.container, retry.exit, retry.deadline))
            }
            return .satisfied
        case .budget:
            guard case .retry = reason else { return .satisfied }
            return history.eligibleExit(for: record.boot.spec.restart) == nil ? .blocked : .satisfied
        }
    }
}


/// Identity is always required. Only starts that depend on a running
/// service also wait for readiness. Exit-policy retries never start peers.
struct LaunchDependencies: Equatable, Sendable {
    let project: ProjectID
    let targets: [String: ContainerID]
    private(set) var running: [String: ContainerID] = [:]

    func observing(_ ready: [String: ContainerID]) -> Self {
        var observation = self
        observation.running = ready.filter { targets[$0.key] == $0.value }
        return observation
    }

    init(_ names: [String], in membership: ProjectMembership) {
        project = membership.id
        targets = Dictionary(
            uniqueKeysWithValues: Set(names).compactMap { name in
                membership[name].id.map { (name, $0) }
            }
        )
    }

    func evaluate(
        _ names: [String],
        in membership: ProjectMembership,
        creating transaction: TransactionID?,
        requireReady: Bool = false
    ) -> LaunchVerdict {
        guard project == membership.id, names.count == targets.count, Set(names) == Set(targets.keys),
            Set(targets.values).count == targets.count
        else { return .blocked }
        for (name, id) in targets {
            switch membership[name] {
            case .assigned(id): continue
            case .reserved(let operation, id) where operation == transaction: continue
            default: return .blocked
            }
        }
        guard requireReady, targets != running else { return .satisfied }
        return .waiting(.running(targets.filter { running[$0.key] != $0.value }))
    }
}
