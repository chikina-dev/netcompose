import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

extension Daemon {
    /// Delivery hints are derived at the resource boundary. Durable scans
    /// can reconstruct them if there is no operation observer.
    func retainUnfinishedResources(_ error: Error, project: String) {
        if let files = try? store.files(project: project, service: "recovery"),
            let abort = try? files.pendingAbort()
        {
            scheduleConfirmation(abort, project: project)
        }
        switch error {
        case let prepared as PreparedLaunchFailure:
            retainUnfinishedResources(prepared.cause, project: project)
        case let unknown as UnknownDecision:
            scheduleConfirmation(unknown.transaction, project: project)
        case let result as ServiceResults:
            for transaction in result.confirmations { scheduleConfirmation(transaction, project: project) }
        case let pending as RecoveryPending:
            for key in pending.retired { scheduleRetirement(key) }
            if pending.needsConfirmation { scheduleConfirmation(pending.transaction, project: project) }
        default: break
        }
    }


    /// Scans supply identities, never closures, live handles or launch intent.
    func discoverWork(_ scan: InventoryScan) async -> Set<ReconciliationTarget> {
        guard serving, !Task.isCancelled else { return [] }
        switch scan {
        case .memory:
            await launches.resources.rescan()
            var targets = Set(confirmations.values.map(\.target))
            if let directory = runtime.guestNames {
                for (owner, binding) in await directory.pending {
                    targets.insert(.guestNames(owner, binding))
                }
            }
            targets.formUnion(inbox.waiting.map(ReconciliationTarget.operation))
            targets.formUnion(pendingDeliveries.map(ReconciliationTarget.submission))
            if let imageReader { targets.insert(.submission(imageReader)) }
            targets.formUnion(exclusions.keys.map(ReconciliationTarget.exclusion))
            targets.formUnion(retirementDeadlines.values.map { .retirement($0.key) })
            if !hostRetries.entries.isEmpty { targets.insert(hostDelivery) }
            do { discoverStartupVerification(try store.pendingShutdown(), into: &targets) } catch {
                reportReviewFailure(error)
            }
            for workspace in workspaces.values {
                for member in await workspace.targets([]) {
                    guard !Task.isCancelled else { return [] }
                    let work = await member.pendingWork
                    if work.transaction != nil,
                        let project = try? store.membership(project: workspace.project)?.id
                    {
                        targets.insert(.project(workspace.project, project))
                    }
                    if work.needsReview, let id = work.target { targets.insert(.container(member.owner, id)) }
                }
            }
            return targets

        case .durable:
            return discoverDurableWork().union([.remoteTransactions])
        }
    }

    func discoverStagedWork() -> [ReconciliationTarget] {
        do {
            return try store.disks.staging().map { .staging($0.key, $0.value) }
        } catch {
            reportReviewFailure(error)
            return []
        }
    }

    /// The wakeup is expendable. A failed read cannot consume the
    /// verification obligation or start another restoration.
    private func discoverStartupVerification(
        _ pending: ShutdownTarget?,
        into targets: inout Set<ReconciliationTarget>
    ) {
        do {
            guard let pending else { return }
            if !pending.permitsAutomaticRecovery, startupReview == nil { reviewAcceptedTargets() }
            guard let review = startupReview, review.handoff == pending,
                let ready = recoveredSession, review.instance == ready.snapshot.instance,
                review.session == ready.snapshot.session
            else {
                if try pending.permitsAutomaticRecovery || permitsShutdownVerification(pending) {
                    targets.insert(.shutdownReview(pending.revision, pending.attempt))
                }
                return
            }
            startupReview?.requestVerification()
            targets.insert(hostDelivery)
        } catch { reportReviewFailure(error) }
    }

    private func discoverDurableWork() -> Set<ReconciliationTarget> {
        var targets = Set<ReconciliationTarget>()
        let work = store.durableWork()
        for failure in work.unknown.values { reportReviewFailure(failure) }
        discoverStartupVerification(work.shutdown, into: &targets)
        targets.formUnion(reviewableOperations(work.operations).map(ReconciliationTarget.operation))
        targets.formUnion(work.stages.map { .staging($0.key, $0.value) })
        for item in work.retired where item.canRetry { targets.insert(.retirement(item.key)) }

        let cleanup = work.network
        targets.formUnion(cleanup.allocations.map(ReconciliationTarget.allocation))
        targets.formUnion(cleanup.unverified.map(ReconciliationTarget.unverifiedAllocation))
        for (id, owner) in cleanup.returns { targets.insert(.container(owner, id)) }
        for (owner, retry) in cleanup.retries { targets.insert(.container(owner, retry.target)) }
        for (name, release) in cleanup.declarations { targets.insert(.retiredNetwork(name, release)) }
        targets.formUnion(work.notices.pending.map(ReconciliationTarget.networkNotice))
        for issues in [cleanup.issues, work.notices.issues, work.owners.issues, work.images.issues] {
            for issue in issues.values { reportReviewFailure(issue) }
        }

        // Image cleanup requires explicit admission. Migration requires the exclusive startup lock.
        for (name, ids) in work.owners.projects {
            for id in ids { targets.insert(.project(name, id)) }
        }
        for (name, ids) in work.owners.transactions {
            for id in ids { targets.insert(.transaction(name, id)) }
        }
        for (owner, ids) in work.owners.containers {
            for id in ids { targets.insert(.unverifiedContainer(owner, id)) }
        }
        for name in work.projectNames {
            do {
                guard let membership = try store.membership(project: name) else { continue }
                targets.insert(.project(name, membership.id))
                for (service, binding) in membership.services {
                    if let id = binding.id {
                        let owner = Owner(project: name, service: service)
                        targets.remove(.unverifiedContainer(owner, id))
                        targets.insert(.container(owner, id))
                    }
                }
            } catch { reportReviewFailure(error) }
        }
        // Physical entries without a trusted owner are diagnostic only.
        if let issues = work.unindexed { updateDiskIsolation(issues) }
        return targets
    }

    /// A failed enumeration preserves the previous quarantine. A successful
    /// inventory replaces only physical entries, never project restrictions.
    func refreshDiskIsolation() throws {
        updateDiskIsolation(try store.unindexedStorage())
    }

    private func updateDiskIsolation(_ issues: [String: Problem]) {
        var current = isolation.filter { !$0.key.hasPrefix("@disk/") }
        for (name, issue) in issues where name.hasPrefix("@disk/") {
            current[name] = .shared(issue)
        }
        isolation = current
    }


    /// A resource release is a new observation opportunity, not another attempt.
    func resumeBackgroundWork() {
        resumeHostWork()
        if serving, hostSchedule != .running, hostRetries.hasWaiters {
            waitingReviews.insert(hostDelivery)
            _ = scheduler()
        }
        guard serving, let reviews, !waitingReviews.isEmpty else { return }
        let pending = waitingReviews
        waitingReviews.removeAll()
        timers.track {
            for target in pending { await reviews.request(target) }
        }
    }

    private func available(_ target: ReconciliationTarget, in name: String) -> Bool {
        let resource: Resource
        switch target {
        case .container(let owner, _): resource = .observing(owner)
        case .allocation(let key): resource = .observing(key.owner)
        default: resource = .project(name)
        }
        if recovery?.contains(name) == true || isBusy(resource) {
            waitingReviews.insert(target)
            return false
        }
        return true
    }


    /// A notification asks the current owner to recheck its work. It cannot
    /// start a new project restoration or grant a launch by itself.
    func review(_ target: ReconciliationTarget) async -> ContinuousClock.Instant? {
        guard !closing, !Task.isCancelled else { return nil }
        guard serving else {
            waitingReviews.insert(target)
            return nil
        }
        do {
            switch target {
            case .shutdownReview(let revision, let attempt):
                guard let pending = try store.pendingShutdown(), pending.revision == revision,
                    pending.attempt == attempt
                else { return nil }
                guard try pending.permitsAutomaticRecovery || permitsShutdownVerification(pending) else {
                    return nil
                }
                guard admission.beginRecovery(.home) else {
                    waitingReviews.insert(target)
                    return nil
                }
                defer { finishRecovery() }
                let current = try await observeNetwork(verifying: pending)
                guard serving else { return nil }
                try refreshStartupReview(in: current)
                startupReview?.requestVerification()
                return nil

            case .remoteTransactions:
                // Keep IPC outside the durable database scan. A fresh
                // observation is still required under the project claim.
                let snapshot = try await inventorySnapshot()
                for (id, name) in snapshot.transactions {
                    guard serving else { return nil }
                    await scheduler().request(.transaction(name, id))
                }
                if BuilderNetwork(snapshot) != nil, serving, await builder?.ownsNetwork != true {
                    try await reconcileBuilder(snapshot)
                }
                return nil

            case .home, .localRestoration:
                return await reviewHostWork()

            case .exclusion(let id): return await reviewExclusion(id)

            case .submission(let id):
                defer { scheduleProject(id) }
                try reviewImageReads(id)
                return nil
            case .operation(let id):
                try reviewResult(id)
                return nil

            case .transaction(let name, let id):
                let snapshot = try store.admissionSnapshot(project: name)
                guard let identity = snapshot.membership?.id else {
                    return try await reviewRemoteAbort(name, id: id)
                }
                let pending = snapshot.decisionsToReview(
                    inherited: inheritedDecisions[name],
                    activeRequests: submittedProjects
                )
                let abort = try store.projectReport(name).pendingAbort()
                if !pending.contains(id) && abort != id {
                    guard abort == nil, try store.projectReport(name).outstandingOperations().isEmpty else {
                        return nil
                    }
                    return try await reviewRemoteAbort(name, id: id, identity: identity)
                }
                return await review(.project(name, identity))

            case .unverifiedContainer(let owner, let id):
                guard try store.membership(project: owner.project)?[owner.service] == .assigned(id),
                    try store.inspect(project: owner.project, service: owner.service).record?.id == id
                else { return nil }
                return await review(.container(owner, id))

            case .unverifiedAllocation(let key):
                guard try store.networkCleanup().allocations.contains(key) else { return nil }
                return await review(.allocation(key))

            case .container(let owner, let id):
                guard let workspace = workspaces[owner.project],
                    let member = try? await workspace.existing(owner.service),
                    await member.containerID == id,
                    workspaces[owner.project] === workspace, serving
                else { return nil }

                // Restart delivery goes through normal project admission. Exit
                // persistence and other repairs never grant a launch permit.
                let launchCheck = await member.launchWaitDeadline(for: id)
                if let due = await member.nextDeadline, due <= clock.now {
                    try await launches.run {
                        if let ticket = await member.reviewDeadlines(for: id) {
                            await self.deliverRestart(member, token: ticket)
                        }
                    }
                }
                if available(target, in: owner.project) {
                    try await reviewStop(member, id: id, in: workspace)
                    try await member.rearmPendingWork(for: id)
                    await registerRestartWait(member, target: id)
                }
                if let launchCheck, launchCheck <= clock.now, hostRetries.entries[owner]?.attempt.target == id
                {
                    await scheduler().request(hostDelivery)
                }
                guard let next = await member.nextDeadline, next > clock.now else { return nil }
                return next

            case .allocation(let key):
                guard available(target, in: key.owner.project),
                    let workspace = workspaces[key.owner.project],
                    let member = try? await workspace.existing(key.owner.service),
                    workspaces[key.owner.project] === workspace, serving
                else { return nil }
                try await member.reviewAllocation(key)
                return nil

            case .guestNames(let owner, let binding):
                try await runtime.guestNames?.refresh(owner, binding: binding)
                return nil

            case .networkNotice(let notice):
                let journal = try store.files(project: "network", service: "receipts")
                guard try journal.hasPendingAcknowledgement(notice) else { return nil }
                let state = try await inventorySnapshot()
                await NetworkCoordinator.notify(
                    notice,
                    for: state.instance,
                    storage: journal,
                    networks: runtime.networkService
                )
                return nil

            case .retiredNetwork(let name, let release):
                return try await reviewRetiredNetwork(name, release: release)

            case .staging(let id, let operation):
                try store.disks.discardStage(id, operation: operation)
                return nil

            case .retirement(let key):
                return await reviewRetirement(key)

            case .project(let name, let id):
                // The journal chooses the scope of each decision. A project
                // notification alone cannot require a project-wide lock.
                return try await reviewConfirmations(in: name, matching: id)
            }
        } catch { reportReviewFailure(error) }
        return nil
    }

    /// A rejected epoch also affects local publications and acknowledgements.
    /// Re-establish the session without scheduling any project restoration.
    private func inventorySnapshot() async throws -> NetworkSnapshot {
        if let current = try? await networkObserver.readOnlySnapshot(), networkAdmission.accepts(current) {
            return current
        }
        try requireAutomaticRecovery()
        guard serving, !Task.isCancelled, admission.beginRecovery(.home) else {
            throw Problem("Network inventory awaiting session handoff")
        }
        defer { finishRecovery() }
        return try await observeNetwork()
    }

    private func reviewRemoteAbort(
        _ project: String,
        id: TransactionID,
        identity: ProjectID? = nil
    ) async throws -> ContinuousClock.Instant? {
        let journal = try store.files(project: project, service: "recovery")
        let inherited = try journal.ownsRemoteAbort(id)
        if !inherited, try journal.pendingAbort() != nil { return nil }
        guard admission.beginRecovery(needsNetworkReset ? .home : .projects([project])) else {
            waitingReviews.insert(.transaction(project, id))
            return nil
        }
        defer { finishRecovery() }

        let inspection = try await inspectNetwork()
        guard serving, try journal.projectIdentity() == identity else { return nil }
        do {
            _ = try await reviewPeerDecision(journal, id: id, inspection: inspection, source: .automatic)
            return nil
        } catch {
            reportReviewFailure(error)
            let remaining = try journal.decisionDelay(for: id, clock: clock)
            return NetworkRetrySchedule.afterFailure(remaining: remaining).map { clock.now + $0 }
        }
    }

    /// The old declaration survives removal of its project. Never resolve
    /// this notification by the name of a newly-created project.
    private func reviewRetiredNetwork(
        _ name: String,
        release: SubnetRelease
    ) async throws -> ContinuousClock.Instant? {
        guard admission.beginRecovery(needsNetworkReset ? .home : .projects([name])) else {
            waitingReviews.insert(.retiredNetwork(name, release))
            return nil
        }
        defer { finishRecovery() }

        let storage = try store.files(project: name, service: "recovery")
        guard try storage.projectIdentity() == nil, try storage.pendingRelease() == release else {
            return nil
        }
        do {
            // A retired project's release can be the last outstanding step
            // in verifying the inherited home. A reused name proves nothing.
            let pending = try store.pendingShutdown()
            let retired = pending?.retiredOwner(of: name)
            let verification = retired != nil && retired == release.owner ? pending : nil
            let observed = try await observeNetwork(verifying: verification)
            guard serving, !Task.isCancelled, try storage.projectIdentity() == nil,
                try storage.pendingRelease() == release
            else { return nil }
            if let current = observed.declarations[name], current.id != release.owner { return nil }
            let owner = DeclarationRelease(
                driver: storage.retirement(release, using: runtime.networkService)
            )
            try await owner.converge(on: launches.resources, as: .networkRelease(release))
            return nil
        } catch let wait as NetworkRetryDeferred {
            return clock.now + NetworkRetrySchedule.remaining(until: wait.until, at: clock.wallNow)
        } catch {
            reportReviewFailure(error)
            let remaining = try storage.releaseDelay(for: release, clock: clock)
            return NetworkRetrySchedule.afterFailure(remaining: remaining).map { clock.now + $0 }
        }
    }

    private func reportReviewFailure(_ error: Error) {
        FileHandle.standardError.write(Data("Background reconciliation pending: \(error)\n".utf8))
    }
}
