import CaseKinds
import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

extension RestorationAttempt {
    /// Only currently missing prerequisites are waits. Always reevaluate
    /// against the complete immutable set, including a peer lost meanwhile.
    func missingDependencies(in project: String, available: (String) -> ContainerID?) -> [Owner] {
        let required = runningPrerequisites
        return dependencyTargets.compactMap { name, id -> Owner? in
            guard required.contains(id), available(name) != id else { return nil }
            return Owner(project: project, service: name)
        }.sorted { $0.service < $1.service }
    }
}


/// Deadlines belong to the original attempt. A busy project keeps its place
/// without consuming an attempt or delaying another project's deadline.
struct HostRetries {
    typealias Instant = ContinuousClock.Instant

    struct Entry {
        let attempt: RestorationAttempt
        let deadline: Instant
        let final: Bool
        var waitingFor: [Owner] = []

        func reason(at clock: any LifecycleClock) -> String {
            if !waitingFor.isEmpty {
                return "Waiting for " + waitingFor.map(\.service).sorted().joined(separator: ", ")
            }
            let action = attempt.needsPool ? "network retry" : "restart pending"
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return action }
            let parts = remaining.components
            let delay = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            return "\(action) from \(clock.wallNow.addingTimeInterval(delay))"
        }

        func due(at now: Instant) -> Bool { waitingFor.isEmpty && deadline <= now }
    }

    private(set) var entries = [Owner: Entry]()
    var owners: Set<Owner> { Set(entries.keys) }
    var hasWaiters: Bool { entries.values.contains { !$0.waitingFor.isEmpty } }

    mutating func updateDependencies(for owner: Owner, attempt: RestorationAttempt, missing: [Owner]) {
        guard entries[owner]?.attempt == attempt, entries[owner]?.waitingFor.isEmpty == false else { return }
        entries[owner]?.waitingFor = missing
    }

    mutating func schedule(
        _ retries: [Owner: RestorationAttempt],
        at now: Instant,
        restoring waits: [Owner: AllocationWait] = [:],
        wallTime: Date = Date()
    ) {
        for (owner, attempt) in retries where entries[owner]?.attempt != attempt {
            entries[owner] = scheduled(attempt, waiting: waits[owner], at: now, wallTime: wallTime)
        }
    }

    private func scheduled(
        _ attempt: RestorationAttempt,
        waiting wait: AllocationWait?,
        at now: Instant,
        wallTime: Date
    ) -> Entry {
        let remaining = wait.map { max(0, min(180, $0.until.timeIntervalSince(wallTime))) } ?? 90
        return Entry(attempt: attempt, deadline: now + .seconds(remaining), final: wait?.final ?? false)
    }

    /// The batch contains only owners due now. Resolve waits against all
    /// outstanding keys, including dependencies deferred in an earlier pass.
    mutating func reconcile(
        _ result: ResourceInventory.Result,
        submitted: [Owner: RestorationAttempt]?,
        at now: Instant,
        wallTime: Date = Date()
    ) {
        let waiting = Set(result.dependencies.map(\.owner))
        if let submitted {
            let attempts = submitted.filter {
                result.prerequisites[$0.key] == nil && !waiting.contains($0.key)
            }
            finish(attempts, retry: result.retry, at: now, restoring: result.waits, wallTime: wallTime)
            postpone(result.prerequisites, at: now)
        } else {
            schedule(result.retry, at: now, restoring: result.waits, wallTime: wallTime)
            schedule(result.prerequisites, at: now)
        }

        // ResourceInventory reports dependencies in topological order.
        for wait in result.dependencies {
            let owner = wait.owner
            let current = entries[owner]
            if submitted != nil, current?.attempt != wait.attempt { continue }
            // A dependency's retry deadline is not evidence that it is
            // running. Preserve the edge until its original UID is ready.
            entries[owner] = Entry(
                attempt: wait.attempt,
                deadline: current?.deadline ?? now,
                final: current?.final ?? false,
                waitingFor: wait.missing
            )
        }
    }

    mutating func cancel(_ owner: Owner) {
        entries[owner] = nil
    }

    func nextDeadline(at now: Instant, blocked: (Owner, RestorationAttempt) -> Bool) -> Instant? {
        entries.compactMap { owner, entry in
            guard entry.waitingFor.isEmpty else { return nil }
            return entry.deadline <= now && blocked(owner, entry.attempt) ? nil : entry.deadline
        }.min()
    }

    func due(at now: Instant, blocked: (Owner, RestorationAttempt) -> Bool) -> [Owner: RestorationAttempt] {
        entries.filter { $0.value.due(at: now) && !blocked($0.key, $0.value.attempt) }.mapValues(\.attempt)
    }

    struct Due {
        fileprivate let attempts: [Owner: RestorationAttempt]

        subscript(_ owner: Owner) -> RestorationAttempt? { attempts[owner] }
    }

    /// The survey can suspend after the alarm. Freeze only unchanged,
    /// still-due owners at the last handoff into the allocation batch.
    func select(
        _ candidates: [Owner: RestorationAttempt],
        at now: Instant
    ) -> Due {
        Due(
            attempts: candidates.filter { owner, attempt in
                guard let entry = entries[owner] else { return false }
                return entry.attempt == attempt && entry.due(at: now)
            }
        )
    }

    mutating func postpone(_ due: [Owner: RestorationAttempt], at now: Instant) {
        for (owner, attempt) in due {
            guard let entry = entries[owner], entry.attempt == attempt else { continue }
            entries[owner] = Entry(attempt: attempt, deadline: now + .seconds(90), final: entry.final)
        }
    }

    mutating func finish(
        _ submitted: [Owner: RestorationAttempt],
        retry: [Owner: RestorationAttempt],
        at now: Instant,
        restoring waits: [Owner: AllocationWait] = [:],
        wallTime: Date = Date()
    ) {
        for (owner, attempt) in submitted {
            guard let entry = entries[owner], entry.attempt == attempt else { continue }
            if retry[owner] == attempt, let wait = waits[owner] {
                entries[owner] = scheduled(attempt, waiting: wait, at: now, wallTime: wallTime)
            } else if retry[owner] == attempt, !entry.final {
                entries[owner] = Entry(attempt: attempt, deadline: now + .seconds(180), final: true)
            } else {
                entries[owner] = nil
            }
        }
    }
}


@CaseKind
enum HostWork: Equatable {
    case idle
    case waiting(HostRetries.Instant)
    case running

    var deadline: HostRetries.Instant? {
        if case .waiting(let deadline) = self { return deadline }
        return nil
    }
}


extension Daemon {
    /// The project claim still excludes automatic retries. A failed
    /// admission leaves the previous owner's attempt and deadline intact.
    func supersedeHostRetries(after proposal: ProjectSubmission, limitingTo names: Set<String>? = nil) async {
        let request = proposal.spec
        guard proposal.operation.boundToTargets, [.start, .restart, .down].contains(request.action) else {
            return
        }
        let selected = request.targets.filter { name, _ in
            if let names { return names.contains(name) }
            return !proposal.operation.completed.contains(name)
        }
        let targets = selected.compactMap { name, id -> String? in
            let owner = Owner(project: request.project, service: name)
            guard let id, hostRetries.entries[owner]?.attempt.target == id else { return nil }
            return name
        }
        await supersedeHostRetries(in: request.project, targets: Set(targets))
        guard request.action == .restart, let workspace = workspaces[request.project] else { return }
        for (name, id) in selected {
            guard let id, let member = try? await workspace.existing(name) else { continue }
            await registerRestartWait(member, target: id)
        }
    }

    /// A running dependency can disappear after admission but before the
    /// reservation. Keep the wait even when returning the unused lease fails.
    func registerRestartWait(_ member: Controller, target: ContainerID) async {
        guard serving else { return }
        do {
            if let entry = hostRetries.entries[member.owner] {
                guard entry.attempt.target == target,
                    try await member.retireReplacedWait(entry.attempt),
                    hostRetries.entries[member.owner]?.attempt == entry.attempt
                else { return }
                hostRetries.cancel(member.owner)
                resumeHostWork()
                return
            }
            if let retry = try await member.restorationWait(for: target) {
                guard serving, hostRetries.entries[member.owner] == nil,
                    await member.permitsRestoration(retry.attempt)
                else { return }
                hostRetries.schedule(
                    [member.owner: retry.attempt],
                    at: clock.now,
                    restoring: [member.owner: retry.wait],
                    wallTime: clock.wallNow
                )
                resumeHostWork()
                return
            }
            guard let workspace = workspaces[member.owner.project],
                let (attempt, recorded) = try await member.claimRestartWait(for: target)
            else { return }
            let missing =
                if let recorded { recorded } else { await workspace.missingDependencies(of: attempt) }
            guard await member.permitsRestoration(attempt), serving,
                workspaces[member.owner.project] === workspace, hostRetries.entries[member.owner] == nil
            else { return }
            if missing.isEmpty {
                let wait =
                    try member.allocationWait(target)
                    ?? AllocationWait(until: clock.wallNow, final: false)
                hostRetries.schedule(
                    [member.owner: attempt],
                    at: clock.now,
                    restoring: [member.owner: wait],
                    wallTime: clock.wallNow
                )
            } else {
                var report = ResourceInventory.Result()
                report.wait(member.owner, attempt: attempt, for: missing)
                receiveRestoration(report)
                try await DeferredAllocation.settle(member, for: attempt)
            }
            resumeHostWork()
        } catch {
            FileHandle.standardError.write(Data("Restart wait pending for \(member.owner): \(error)\n".utf8))
        }
    }

    func supersedeHostRetries(in project: String, targets: Set<String>) async {
        guard let scope = workspaces[project] else { return }
        for (owner, entry) in hostRetries.entries
        where owner.project == project && targets.contains(owner.service) {
            guard hostRetries.entries[owner]?.attempt == entry.attempt else { continue }
            hostRetries.cancel(owner)
            if let member = try? await scope.existing(owner.service) {
                await member.cancelRestoration(entry.attempt)
            }
        }
        resumeHostWork()
    }

    func discardExpiredRetries(in project: String) async {
        guard let scope = workspaces[project] else { return }
        for (owner, entry) in hostRetries.entries where owner.project == project {
            if let member = try? await scope.existing(owner.service),
                await member.permitsRestoration(entry.attempt)
            {
                continue
            }
            if hostRetries.entries[owner]?.attempt == entry.attempt { hostRetries.cancel(owner) }
        }
        resumeHostWork()
    }


    var hostDelivery: ReconciliationTarget { poolReview == nil ? .home : .localRestoration }

    private func blocksRestoration(_ owner: Owner, _ attempt: RestorationAttempt) -> Bool {
        if poolReview != nil && attempt.needsPool { return true }
        let claim = Resource.restoring(owner, attempt)
        if let recovery, attempt.needsPool || !recovery.isAvailable([claim]) { return true }
        return isBusy(claim)
    }

    private func nextHostDeadline() -> HostRetries.Instant? {
        guard serving else { return nil }
        if startupReview?.verificationDue == true, hostRetries.entries.isEmpty, homeAvailable {
            return clock.now
        }
        return hostRetries.nextDeadline(at: clock.now, blocked: blocksRestoration)
    }

    /// Admission release also wakes overdue owners whose project was busy.
    func resumeHostWork() {
        guard !closing, hostSchedule != .running else { return }
        let next = nextHostDeadline()
        guard next != hostSchedule.deadline else { return }
        hostSchedule = next.map(HostWork.waiting) ?? .idle
        timers.track { [weak self] in await self?.publishHostDeadline() }
    }

    private func publishHostDeadline() async {
        guard serving, hostSchedule != .running else { return }
        await scheduler().replace(hostDelivery, at: hostSchedule.deadline)
    }

    /// A manual start can satisfy an un-timed dependency. Inspect its
    /// original UID on both state change and periodic rediscovery.
    func refreshDependencies() async {
        for (owner, entry) in hostRetries.entries where !entry.waitingFor.isEmpty {
            guard let workspace = workspaces[owner.project] else { continue }
            let missing = await workspace.missingDependencies(of: entry.attempt)
            if workspaces[owner.project] === workspace {
                hostRetries.updateDependencies(for: owner, attempt: entry.attempt, missing: missing)
            }
        }
    }

    /// Publication may be visible just before the owning grant is
    /// released. Deliver the dependency wakeup after that release, even
    /// if an earlier observer already cleared the dependency wait.
    func notifyRestoredDependents(of owner: Owner, target: ContainerID) {
        guard serving,
            hostRetries.entries.contains(where: { dependent, entry in
                dependent.project == owner.project && entry.attempt.dependencyTargets[owner.service] == target
                    && entry.due(at: clock.now) && !blocksRestoration(dependent, entry.attempt)
            })
        else { return }
        let target = hostDelivery
        timers.track { [weak self] in _ = await self?.review(target) }
    }

    func reviewHostWork() async -> HostRetries.Instant? {
        guard hostSchedule != .running else { return nil }
        await refreshDependencies()
        guard serving, hostSchedule != .running else { return nil }
        guard let deadline = nextHostDeadline(), deadline <= clock.now else {
            resumeHostWork()
            return hostSchedule.deadline
        }

        hostSchedule = .running
        let observingPool = poolReview
        let due = hostRetries.due(at: clock.now, blocked: blocksRestoration)
        if !due.isEmpty {
            await retryHostReservations(due)
            await refreshDependencies()
        }

        if let review = startupReview, review.verificationDue, hostRetries.entries.isEmpty,
            homeAvailable, !closing
        {
            startupReview?.beginVerification()
            await verifyPendingStartup(review)
        }
        hostSchedule = nextHostDeadline().map(HostWork.waiting) ?? .idle
        if observingPool == nil, let submitted = poolReview {
            await retryObservers[submitted]?.value
        }
        return hostSchedule.deadline
    }

    func receiveRestoration(
        _ result: ResourceInventory.Result,
        submitted: [Owner: RestorationAttempt]? = nil
    ) {
        for (name, issue) in result.conflicts { isolation[name] = .shared(issue) }
        hostRetries.reconcile(result, submitted: submitted, at: clock.now, wallTime: clock.wallNow)
        persistPrerequisites(result.prerequisites)
    }

    private func postponeHostReservations(_ waiting: [Owner: RestorationAttempt]) {
        hostRetries.postpone(waiting, at: clock.now)
        persistPrerequisites(waiting)
    }

    private func persistPrerequisites(_ waiting: [Owner: RestorationAttempt]) {
        let deadline = clock.wallNow.addingTimeInterval(90)
        for (owner, attempt) in waiting where hostRetries.entries[owner]?.attempt == attempt {
            do {
                let files = try store.files(project: owner.project, service: owner.service)
                try files.postponeAllocation(attempt, until: deadline)
            } catch {
                FileHandle.standardError.write(
                    Data("Cannot persist network wait for \(owner): \(error)\n".utf8)
                )
            }
        }
    }

    private func retryHostReservations(_ due: [Owner: RestorationAttempt]) async {
        // A dependency wakeup can concern a guest without a NIC. Such a
        // restart still needs the ordinary inventory and admission checks,
        // but no address plan or management session.
        var local = [Owner: RestorationAttempt]()
        for (owner, attempt) in due {
            guard let workspace = workspaces[owner.project],
                let member = try? await workspace.existing(owner.service),
                await member.containerID == attempt.target,
                await member.restoreBoot?.spec.networks.isEmpty == true,
                await !member.needsNetworkObservation, await !member.hasPendingRelease
            else { continue }
            local[owner] = attempt
        }
        if !local.isEmpty { await reconcileRetries(local, networkReady: false) }

        let connected = due.filter { local[$0.key] == nil }
        guard !connected.isEmpty else { return }
        guard poolReview == nil else { return }

        // The pool can wait for networkd. Release the delivery slot now so
        // the next dependency wakeup may still reach local owners.
        let id = UUID()
        poolReview = id
        retryObservers[id] = Task {
            defer {
                poolReview = nil
                retryObservers[id] = nil
                resumeBackgroundWork()
            }
            guard serving else { return }
            guard await prepareNetworkForRetry(), recovery == nil else {
                postponeHostReservations(connected)
                return
            }
            await reconcileRetries(connected, networkReady: true)
        }
    }

    private func trackRetryOwners(_ inventory: ResourceInventory.Classified, grant: Admission.Grant) {
        let id = UUID()
        retryObservers[id] = Task {
            defer {
                retryObservers[id] = nil
                resumeBackgroundWork()
            }
            do {
                let result = try await settleOwners(inventory, grant: grant, retrying: true)
                if result.failures.isEmpty { startupReview?.requestVerification() }
            } catch {
                if !closing {
                    FileHandle.standardError.write(Data("Retry observation pending: \(error)\n".utf8))
                }
            }
        }
    }

    private func reconcileRetries(_ due: [Owner: RestorationAttempt], networkReady: Bool) async {
        let due = due.filter { owner, attempt in
            hostRetries.entries[owner]?.attempt == attempt && !isBusy(.restoring(owner, attempt))
        }
        guard !due.isEmpty else { return }
        let names = Set(due.keys.map(\.project))
        let claims = due.map { Resource.restoring($0.key, $0.value) }
        guard serving, admission.claim(claims, action: .start) else {
            // No external attempt was made. Reconsider on release of the conflicting owner.
            waitingReviews.insert(.home)
            return
        }
        var transferred = false
        defer { if !transferred { leave(claims) } }

        var plans = [ResourceInventory]()
        for name in names.sorted() {
            do {
                let scope = try await liveInventory(in: name, repairing: false)
                let plan = try await scope.plan(in: workspace(name))
                if let issue = plan.issue { throw issue }
                if let partition = scope.partition { isolation[name] = .services(partition) }
                plans.append(plan)
            } catch {
                FileHandle.standardError.write(Data("Cannot inspect \(name): \(error)\n".utf8))
            }
        }

        let evaluated = Set(plans.flatMap(\.ordered).map(\.owner))
        let selected = hostRetries.select(due.filter { evaluated.contains($0.key) }, at: clock.now)
        postponeHostReservations(due.filter { !evaluated.contains($0.key) })
        let submitted = selected.attempts
        guard !submitted.isEmpty else { return }

        do {
            var observed: NetworkSnapshot?
            for member in plans.flatMap(\.ordered) where submitted[member.owner] != nil {
                guard await member.needsNetworkObservation else { continue }
                let current = try await runtime.networkService.inspect()
                guard networkAdmission.accepts(current) else { throw Problem("Network session changed") }
                observed = current
                break
            }
            let inventory = try await ResourceInventory.classify(
                plans,
                networks: runtime.networkService,
                mode: .retry(selected),
                networkReady: networkReady,
                observed: observed
            )
            let ready = inventory.observation.ready
            guard ready.allSatisfy({ submitted[$0.key] == $0.value }) else {
                throw Problem("Unexpected recovery participant")
            }
            let resolved = submitted.filter { ready[$0.key] == nil }
            receiveRestoration(inventory.observation.outcome, submitted: resolved)
            guard !ready.isEmpty else {
                if inventory.observation.outcome.failures.isEmpty { startupReview?.requestVerification() }
                return
            }

            let grant = try admission.grant(for: claims)
            transferred = true
            relinquish(grant, owners: Set(due.keys).subtracting(ready.keys))
            trackRetryOwners(inventory, grant: grant)
        } catch {
            postponeHostReservations(submitted)
            FileHandle.standardError.write(Data("Network retry failed: \(error)\n".utf8))
        }
    }
}


/// Deferring a replacement and returning its unused lease are separate
/// observations. A failed return remains owned by the allocation journal.
struct DeferredAllocation: ResourceReconciliation {
    enum Proposal: Equatable, Sendable {
        case observe(ContainerID)
        case release(ContainerID)
    }

    let member: Controller
    let attempt: RestorationAttempt
    private(set) var release: AllocationRelease?
    private(set) var finished = false

    static func settle(_ member: Controller, for attempt: RestorationAttempt) async throws {
        let scope = Self(member: member, attempt: attempt)
        try await scope.converge(
            on: member.launches.resources,
            as: .deferredAllocation(attempt.target, attempt.diagnosticID)
        )
    }

    func nextProposal() -> Proposal? {
        guard !finished else { return nil }
        return release == nil ? .observe(attempt.target) : .release(attempt.target)
    }

    mutating func apply(_ proposal: Proposal) async throws {
        guard proposal == nextProposal() else { throw Problem("Stale deferred allocation") }
        switch proposal {
        case .observe:
            release = try await member.deferRestoration(attempt)
            finished = release == nil
        case .release(let target):
            guard let release, release.target == target else { throw Problem("Changed deferred owner") }
            try await release.deliver(to: member)
            finished = true
        }
    }

    func resolve() throws {
        guard finished else { throw Problem("Unconfirmed deferred allocation") }
    }
}
