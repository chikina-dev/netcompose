import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import Session

/// A bounded series of wakeups. Only an actual network decision consumes
/// the durable operation's budget. A later scan can rediscover a lost series.
struct Confirmation: Equatable, Sendable {
    enum Stage: CaseIterable, Sendable {
        case first, second, last

        var delay: Duration {
            switch self {
            case .first: .seconds(1)
            case .second: .seconds(3)
            case .last: .seconds(10)
            }
        }

        var next: Stage? {
            switch self {
            case .first: .second
            case .second: .last
            case .last: nil
            }
        }
    }

    let target: ReconciliationTarget
    let stage: Stage
    let deadline: ContinuousClock.Instant
    private let reservation = UUID()

    init(
        _ target: ReconciliationTarget,
        at now: ContinuousClock.Instant,
        stage: Stage = .first,
        delay: Duration? = nil
    ) {
        self.target = target
        self.stage = stage
        deadline = now + (delay ?? stage.delay)
    }

    func retry(at now: ContinuousClock.Instant) -> Self? {
        stage.next.map { Self(target, at: now, stage: $0) }
    }
}


extension Daemon {
    private func confirmation(
        _ id: TransactionID,
        target: ReconciliationTarget,
        in storage: any ManagedStorage
    ) -> Confirmation {
        let delay = try? storage.decisionDelay(for: id, clock: clock)
        // A lost notification starts a new observation series. Preserve any
        // future dispatch deadline, but never spin on an already expired one.
        return Confirmation(target, at: clock.now, delay: delay == .zero ? nil : delay)
    }

    func scheduleConfirmation(_ id: TransactionID, project: String) {
        guard !closing, confirmations[id] == nil,
            let storage = try? store.files(project: project, service: "recovery")
        else { return }
        guard let identity = try? store.membership(project: project)?.id else {
            guard let release = try? storage.pendingRelease(), release.id == id,
                let delay = try? storage.releaseDelay(for: release, clock: clock)
            else { return }
            let scheduler = scheduler()
            let deadline = clock.now + delay
            timers.track { await scheduler.request(.retiredNetwork(project, release), at: deadline) }
            return
        }
        let entry = confirmation(id, target: .project(project, identity), in: storage)
        confirmations[id] = entry
        let scheduler = scheduler()
        timers.track { await scheduler.request(entry.target, at: entry.deadline) }
    }

    func reviewConfirmations(
        in name: String,
        matching identity: ProjectID
    ) async throws -> ContinuousClock.Instant? {
        let target = ReconciliationTarget.project(name, identity)
        let snapshot: AdmissionSnapshot
        let storage: any ManagedStorage
        let abort: TransactionID?
        do {
            snapshot = try store.admissionSnapshot(project: name)
            storage = try store.files(project: name, service: "recovery")
            abort = try storage.pendingAbort()
        } catch {
            // The inventory itself is unavailable. Keep existing deadlines
            // without treating the failed read as an abort or a dispatch.
            let next = confirmations.values.filter { $0.target == target }.map(\.deadline).min()
            if let next { return max(next, clock.now + .seconds(1)) }
            throw error
        }
        guard snapshot.membership?.id == identity else {
            confirmations = confirmations.filter { $0.value.target != target }
            return nil
        }

        var pending = snapshot.decisionsToReview(
            inherited: inheritedDecisions[name],
            activeRequests: submittedProjects
        )
        if let abort { pending.insert(abort) }
        if let workspace = workspaces[name] {
            for member in await workspace.targets([]) {
                if let id = await member.pendingTransaction { pending.insert(id) }
            }
        }
        for (id, entry) in confirmations where entry.target == target { pending.insert(id) }

        var blocked = Set<TransactionID>()
        var pass = ReconciliationPass<TransactionID>()
        while serving, !Task.isCancelled {
            let work = pending.map { id in
                let deadline = confirmations[id]?.deadline
                return PendingWork(
                    id: id,
                    priority: .verify,
                    readiness: deadline.map { .until($0) } ?? .ready
                )
            }
            switch try pass.next(from: work, at: clock.now) {
            case .perform(let id):
                guard let entry = confirmations[id] else {
                    confirmations[id] = confirmation(id, target: target, in: storage)
                    continue
                }
                guard entry.target == target else {
                    pending.remove(id)
                    continue
                }
                let result = await confirm(id, project: name, matching: identity)
                guard confirmations[id] == entry else { continue }
                pending.remove(id)
                switch result {
                case .complete: confirmations[id] = nil
                case .retry: confirmations[id] = entry.retry(at: clock.now)
                case .deferred(let until):
                    confirmations[id] = Confirmation(
                        target,
                        at: clock.now,
                        stage: entry.stage,
                        delay: NetworkRetrySchedule.remaining(until: until, at: clock.wallNow)
                    )
                case .postpone: confirmations[id] = Confirmation(target, at: clock.now, stage: entry.stage)
                case .busy: blocked.insert(id)
                }
            case .yield: return clock.now
            case .wait, .complete:
                return confirmations.compactMap { id, entry in
                    entry.target == target && !blocked.contains(id) ? entry.deadline : nil
                }.min()
            }
        }
        return nil
    }


    private enum ConfirmationResult {
        case complete, busy, retry, postpone
        case deferred(Date)
    }

    private enum ConfirmationScope {
        case local([Resource])
        case shared(RecoveryScope)
    }

    private func confirmationScope(_ id: TransactionID, in name: String) async throws -> ConfirmationScope {
        let files = try store.files(project: name, service: "recovery")
        let decisions = try files.outstandingOperations()
        if inheritedDecisions[name]?.contains(id) != true, isolation[name] == nil,
            let decision = decisions.first(where: { $0.change.id == id }),
            decision.committed || decision.needsOwnerReview(activeRequests: submittedProjects),
            let targets = decision.independentTargets(among: decisions),
            let project = workspaces[name]
        {
            if needsNetworkReset, await project.requiresNetworkForConfirmation(of: targets) {
                return .shared(.home)
            }
            let claims = await project.executionClaims(for: Set(targets.keys), action: .start)
            if claims.allSatisfy({ $0.executionTarget != nil }) { return .local(claims) }
        }
        if needsNetworkReset { return .shared(.home) }
        return .shared(await recoveryClaims(.projects([name])))
    }

    func decisionScope(for project: String) async -> RecoveryScope {
        if await networkNeedsRepair() { return .home }
        return await recoveryClaims(.projects([project]))
    }

    /// The resource owns the original transaction. Its receipt permits
    /// another admission check, never the deletion itself.
    func reviewWithdrawal(
        _ registration: DecisionRegistration,
        holding resources: [Resource],
        using delivery: DecisionDelivery
    ) async throws -> WithdrawalConfirmation {
        let key = registration.key
        let name = key.project
        guard serving else { throw CancellationError() }
        let observation = NetworkObservationPermit.decision(registration, delivery)
        let inspection = try await inspectNetwork(holding: resources, permission: observation)
        let journal = try store.files(project: name, service: "recovery")
        guard
            let confirmation = try await reviewPeerDecision(
                journal,
                id: key.transaction,
                inspection: inspection,
                source: .registered(registration, delivery)
            ), serving
        else {
            throw UnknownDecision(transaction: key.transaction)
        }
        if case .shared = isolation[name] {
            _ = try await reconcileProject(
                name,
                inspection: inspectNetwork(holding: resources),
                intent: .prepareCommand(superseding: []),
                budget: .automatic
            )
        }
        return confirmation
    }

    func reconcileDecision(_ job: DecisionResumption, using delivery: DecisionDelivery) async -> Output {
        let retry = job.receipt.key
        let command = job.command
        let name = retry.project
        do {
            let original = job.original
            guard serving else { throw CancellationError() }
            let observation = NetworkObservationPermit.decision(job.receipt, delivery)
            let inspection = try await inspectNetwork(permission: observation)
            guard serving, let permission = try delivery.retry(job.receipt, for: command) else {
                return retryResponse(retry, original: original, incoming: command)
            }
            defer { permission.closeDecision() }
            if case .shared = isolation[name] {
                let suspended = await workspaces[name]?.targets([]) ?? []
                for member in suspended where await member.hasGuest {
                    throw Problem("Live member still owns the pending decision")
                }
                _ = try await reconcileProject(
                    name,
                    inspection: inspection,
                    intent: .prepareCommand(superseding: []),
                    budget: permission
                )
            } else {
                let files = try store.files(project: name, service: "recovery")
                try await workspace(name).reconcile(
                    inspection,
                    operations: files.outstandingOperations(),
                    budget: permission
                )
            }
            try reviewResult(retry.operation)
            return retryResponse(retry, original: original, incoming: command)
        } catch {
            return Output(code: 2, stderr: "Decision pending: \(error)\n", operationID: retry.operation)
        }
    }

    /// Settlement is tied to the old request. A changed definition, build
    /// or foreground stream still needs its own normal admission.
    private func retryResponse(
        _ retry: DecisionRetry,
        original: OperationRequest?,
        incoming: any CommandInput
    ) -> Output {
        let prior = observeResult(retry.operation)
        guard prior.code == 0, let original, original.action == .up else { return prior }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if incoming.command.kind != .foregroundUp, let submitted = try? encoder.encode(original.command),
            submitted == (try? encoder.encode(incoming.command))
        {
            return prior
        }
        return Output(
            code: 1,
            stderr: "Previous decision confirmed. Run up again to apply this request.\n",
            operationID: retry.operation
        )
    }

    private func confirm(
        _ id: TransactionID,
        project name: String,
        matching identity: ProjectID
    ) async -> ConfirmationResult {
        let scope: ConfirmationScope
        do { scope = try await confirmationScope(id, in: name) } catch { return .postpone }
        guard serving, !Task.isCancelled else { return .busy }
        let acquired: Bool
        switch scope {
        case .local(let claims): acquired = admission.claim(claims, action: nil)
        case .shared(let scope): acquired = admission.beginRecovery(scope)
        }
        guard acquired else {
            waitingReviews.insert(.project(name, identity))
            return .busy
        }
        let recoveryID = admission.recoveryID
        defer {
            switch scope {
            case .local(let claims): leave(claims)
            case .shared:
                if admission.recoveryID == recoveryID { finishRecovery() }
            }
        }

        do {
            guard try store.membership(project: name)?.id == identity else { return .complete }
            let file = try store.files(project: name, service: "recovery")
            let operations = try file.outstandingOperations()
            let abort = try file.pendingAbort()
            guard abort == id || operations.contains(where: { $0.change.id == id }) else { return .complete }

            if let candidate = operations.first(where: { $0.change.id == id }),
                !candidate.committed, inheritedDecisions[name]?.contains(id) != true,
                candidate.needsOwnerReview(activeRequests: submittedProjects)
            {
                // The recovery claim excludes new submissions. An existing
                // queue owner can outlive its waiter or complete during a scan.
                guard try await abandonUnowned(id, in: name, matching: identity) else { return .postpone }
            }
            if case .local(let claims) = scope {
                guard isolation[name] == nil,
                    let current = operations.first(where: { $0.change.id == id }),
                    let targets = current.independentTargets(among: operations),
                    Set(targets.keys) == Set(claims.compactMap(\.executionTarget))
                else { return .retry }
                let project = workspace(name)
                let inspection: NetworkInspection?
                if await project.requiresNetworkForConfirmation(of: targets) {
                    let snapshot = try await networkObserver.readOnlySnapshot()
                    guard networkAdmission.accepts(snapshot) else { return .retry }
                    inspection = NetworkInspection(proposed: snapshot)
                } else {
                    inspection = nil
                }
                guard serving, !Task.isCancelled, try store.membership(project: name)?.id == identity else {
                    return .retry
                }
                try await project.reconcile(
                    inspection,
                    operations: operations,
                    budget: .automatic,
                    localConfirmation: id
                )
                return .complete
            }

            let restriction = isolation[name]
            var partition: (any RestrictedInventory)?
            if case .services(let restricted) = restriction {
                try restricted.validate(operations)
                partition = restricted
            } else if restriction != nil {
                // A failed observation during initial classification must
                // remain observable without giving a live workspace a cold grant.
                guard let inherited = inheritedDecisions[name],
                    inherited.contains(id) || (abort == id && inherited.abort == id)
                else { return .retry }
                let current = await workspaces[name]?.targets([]) ?? []
                for member in current where await member.hasGuest { return .retry }
                let latest = try await inspectNetwork()
                guard serving, !Task.isCancelled, try store.membership(project: name)?.id == identity else {
                    return .retry
                }
                try store.requireIndexedStorage(project: name)
                let discovery = DiscoveredProject { try store.discover(project: name) }
                let plan = try await reopen(
                    name,
                    discovery: discovery,
                    inspection: latest,
                    budget: .automatic
                )
                let classified = try await ResourceInventory.classify(
                    [plan],
                    networks: runtime.networkService,
                    mode: .startup,
                    observed: latest.snapshot
                )
                _ = try await restoreInventory(classified)
                return .complete
            }

            let inspection = try await inspectNetwork()
            let snapshot = inspection.snapshot
            guard serving, !Task.isCancelled, try store.membership(project: name)?.id == identity else {
                return .retry
            }
            // Neither publication nor withdrawal inherits another declaration's budget.
            let localConfirmation =
                operations.count > 1 && inheritedDecisions[name]?.contains(id) != true
                && operations.contains {
                    $0.change.id == id && $0.independentTargets(among: operations) != nil
                }
            if !localConfirmation,
                operations.contains(where: {
                    snapshot.transactions[$0.change.id] == name && !$0.canRetryConfirmation
                })
            {
                return .complete
            }
            try await workspace(name).reconcile(
                inspection,
                operations: operations,
                within: partition,
                budget: .automatic,
                localConfirmation: localConfirmation ? id : nil
            )
            return .complete
        } catch let wait as NetworkRetryDeferred {
            return .deferred(wait.until)
        } catch is DecisionReservationFailure {
            if let storage = try? store.files(project: name, service: "recovery") {
                do {
                    if try storage.decisionDelay(for: id, clock: clock) == nil { return .complete }
                } catch { return .postpone }
            }
            return .postpone
        } catch { return .retry }
    }
}
