import Foundation

#if !STANDALONE_SCOPE
    import Domain
    import TestModel
#endif

enum IndependentLaunchCut: String, CaseIterable, Sendable {
    case admitted, attached, verified, dispatched
}


/// The oracle advances only on externally observed sends and committed
/// writes. A prefix ending at one owner enables only that owner's faults.
struct AbortTrace: Sendable {
    enum Cut: String, Sendable {
        case intake, reservation, claimBefore, claimAfter, abortBefore, abortAfter, settlement
        case ackBefore, ackAfter, acknowledgement, healthy
    }

    enum Owner {
        case peer, adopted, claimed, resolved, notice, done

        var faults: [Cut] {
            switch self {
            case .peer: [.intake] + Owner.adopted.faults
            case .adopted: [.claimBefore, .claimAfter] + Owner.claimed.faults
            case .claimed: [.reservation, .abortBefore, .abortAfter] + Owner.resolved.faults
            case .resolved: [.settlement] + Owner.notice.faults
            case .notice: [.ackBefore, .ackAfter, .acknowledgement]
            case .done: []
            }
        }

        func interrupted(at cut: Cut) -> Self {
            switch cut {
            case .intake: .peer
            case .reservation: self == .claimed ? .claimed : .adopted
            case .claimBefore: .adopted
            case .claimAfter, .abortBefore: .claimed
            case .abortAfter, .settlement: .resolved
            case .ackBefore, .ackAfter, .acknowledgement: .notice
            case .healthy: .done
            }
        }
    }

    let cuts: [Cut]
    var rule: String {
        "boundary/executed/remoteAbort/" + cuts.map(\.rawValue).joined(separator: "/")
    }

    static let required: [Self] = {
        var cases = [Self]()
        func visit(_ owner: Owner, _ path: [Cut]) {
            cases.append(Self(cuts: path))
            guard path.count < 3 else { return }
            for fault in owner.faults {
                visit(owner.interrupted(at: fault), path + [fault])
            }
        }
        visit(.peer, [])
        return cases
    }()
}


enum ResourceMutation: String, CaseIterable, Sendable {
    case rebasedRestart, lostStopDelivery, ignoredDefinitionDelay, disabledScans, resetCleanupBudget
    case lostRetirement, missingDiskOwner, sharedDecodeFailure, erasedBackoff

    var rule: String { "mutation/resource/\(rawValue)" }
}


enum ReleaseHistory: String, CaseIterable, Sendable {
    case before, after, missingWakeBefore, missingWakeAfter, coldBefore, coldAfter, reuse

    var rule: String { "boundary/executed/releaseHistory/\(rawValue)" }
    var applied: Bool { self == .after || self == .missingWakeAfter || self == .coldAfter }
    var cold: Bool { self == .coldBefore || self == .coldAfter }
}


enum StorageBoundary: String, CaseIterable, Sendable {
    case unexpectedLeaf, symlink, wrongConfig, duplicatePath, missingConfig, partialUnlink, missingDetail
    case reservationFailed, replacement, sharedDeadline, shutdown, exhausted, lostNotice
    case serviceBinding, diskBinding, changedCopy, newSource, sourceLock, changeDuringCleanup,
        finishedMove

    var rule: String { "boundary/executed/storageHandoff/\(rawValue)" }
}


enum ActivationBoundary: String, CaseIterable, Sendable {
    case projectReplaced, serviceReplaced, dependencyReplaced, unrelatedService, closed
    case expiredMutation, missingReceipt, missingDecision, delayedHold
    case lateReply, rejectedRetirement, independentRetry, acceptedReply
    case discoverCommit, discoverAbort, busyProject, failedReservation, duplicateNotice, conflictingReceipt

    var rule: String {
        let origin: String
        switch self {
        case .projectReplaced, .serviceReplaced, .dependencyReplaced, .unrelatedService, .closed:
            origin = "constructed"
        default: origin = "executed"
        }
        return "boundary/\(origin)/activationHandoff/\(rawValue)"
    }
}


enum CleanupBoundary: String, CaseIterable, Sendable {
    case roundTrip, legacy, ambiguous, empty, missingLease, negative, excessive, newGeneration
    case offline, applied, exhausted, lostNotice
    case firstWait, lastWait, lostFinalDefinition, requestWrite, waitingDependency

    var rule: String {
        let origin: String
        switch self {
        case .roundTrip, .legacy, .ambiguous, .empty, .missingLease, .negative, .excessive, .newGeneration:
            origin = "constructed"
        case .offline, .applied, .exhausted, .lostNotice, .firstWait, .lastWait, .lostFinalDefinition,
            .requestWrite, .waitingDependency:
            origin = "executed"
        }
        return "boundary/\(origin)/networkCleanup/\(rawValue)"
    }
}


enum RestartBoundary: String, CaseIterable, Sendable {
    case savedFailure, cleanExit, unknownStatus, exhausted, foreignExit, consumed, interruptedStop, cancelled
    case lostNotice, duplicateNotice, failedWrite, isolated, sameDeadline, obsoleteOwner

    var rule: String {
        let origin: String
        switch self {
        case .savedFailure, .cleanExit, .unknownStatus, .exhausted, .foreignExit, .consumed, .interruptedStop,
            .cancelled:
            origin = "constructed"
        case .lostNotice, .duplicateNotice, .failedWrite, .isolated, .sameDeadline, .obsoleteOwner:
            origin = "executed"
        }
        return "boundary/\(origin)/restart/\(rawValue)"
    }
}


enum StopHandoffCase: String, CaseIterable, Sendable {
    case disconnectFirst, shutdownWhileQueued, deadlineDuringStop, superseded, liveGuest, retryWrite
    case retryConfirmation, staleRejection, failedInterruption, expiredBeforeAcceptance

    var rule: String { "boundary/executed/stopHandoff/\(rawValue)" }
}


enum ScheduleCase: String, CaseIterable, Sendable {
    case earliest, postpone, remove, simultaneous, duringReview, staleCompletion, cancelledReview
    case priority, deadline, independent, stalled, progress, cycle, duplicate, limited, blocked
    case sharedSleep, lateWake, concurrentDelivery, memoryScan, durableScan, closed
    case lostRelease, retirement, exhausted, changedOwner, busy, confirmation, changedProject, hostWait

    var rule: String {
        let origin: String
        switch self {
        case .sharedSleep, .lateWake, .concurrentDelivery, .memoryScan, .durableScan, .closed,
            .lostRelease, .retirement, .exhausted, .changedOwner, .busy, .confirmation, .changedProject,
            .hostWait:
            origin = "executed"
        default: origin = "constructed"
        }
        return "boundary/\(origin)/schedule/\(rawValue)"
    }
}


enum TargetCase: String, CaseIterable, Sendable {
    case missingResult, duplicateResult, extraResult, staleResult, exactResult
    case reserved, unverifiable, replacedWhileWaiting, resolved, noController
    case revoked, differentProject, successor, dependencyReplaced, independent
    case isolated, isolatedDependency, missingDependency, stalePartition, differentReservation, closed

    var rule: String { "boundary/constructed/targets/\(rawValue)" }
}


enum InventoryFault: String, CaseIterable, Sendable {
    case missingDetail, malformedDetail, wrongOperation, wrongBinding, trashOnly
    case wrongService, wrongManualBit, foreignGroup
    case missingProject, missingContainer
    case committed, rejected, laterValue, missingDatabase, failedStatement

    var rule: String { "boundary/constructed/inventory/\(rawValue)" }
}


enum MigrationBoundary: String, CaseIterable, Sendable {
    case replacedDirectory, changedInventory, sourceBusy, targetBusy
    case missingOriginalConfig, missingOriginalDisk, missingOriginalLog

    var rule: String { "boundary/executed/migration/\(rawValue) -> keep remaining sources until verified" }
}

enum AtomicBoundary: String, Codable, CaseIterable, Sendable {
    case before, betweenWrites, beforeCommit, afterCommit
}

var actionExpectations: [State: [Action: Plan]] {
    let keep = Plan.perform([])
    let create = Plan.perform([.prepare, .start])
    let start = Plan.perform([.start])
    let stop = Plan.perform([.stop])
    let restart = Plan.perform([.stop, .start])
    let exec = Plan.perform([.exec])
    let remove = Plan.perform([.remove])
    let stopAndRemove = Plan.perform([.stop, .remove])

    let inactive: [Action: Plan] = [
        .up: start, .start: start, .stop: keep,
        .restart: start, .exec: .reject, .down: remove,
    ]
    let busy: [Action: Plan] = [
        .up: .wait, .start: .wait, .stop: .wait,
        .restart: .wait, .exec: .reject, .down: .wait,
    ]

    let rows: [State: [Action: Plan]] = [
        .absent: [
            .up: create, .start: .reject, .stop: keep,
            .restart: .reject, .exec: .reject, .down: keep,
        ],

        .creating: busy,
        .created: inactive,
        .starting: busy,

        .running: [
            .up: keep, .start: keep, .stop: stop,
            .restart: restart, .exec: exec, .down: stopAndRemove,
        ],

        .stopping: busy,
        .stopped: inactive,
        .exited: inactive,
        .removing: busy,

        .failed: [
            .up: .reconcile, .start: .reject, .stop: .reconcile,
            .restart: .reject, .exec: .reject, .down: .reconcile,
        ],
    ]

    return rows
}


extension RestartPolicy {
    static func examples(limit: Int = 2) -> [Self] {
        Kind.allCases.map { kind in
            switch kind {
            case .no: .no
            case .always: .always
            case .unlessStopped: .unlessStopped
            case .onFailure: .onFailure(limit)
            }
        }
    }
}


enum Evidence {
    static let mutations = [
        "mutation/commit -> hold automatic restart",
        "mutation/attachment -> reject stale binding",
        "mutation/removal -> require all stops",
        "mutation/attempts -> forbid fourth attempt",
        "mutation/exit -> stop and shutdown retain exit evidence",
        "mutation/publication -> rescan after group change",
        "mutation/recovery -> reject replacement release",
        "mutation/obligation -> retain a notice during inspection",
        "mutation/obligation -> preserve sibling after cancellation",
    ]

    enum Contract: String, CaseIterable {
        case container, transaction, attachment, storage, recovery, daemon
    }


    static func action(_ state: State, _ action: Action, _ plan: Plan) -> String {
        "action/\(state.rawValue)/\(action.rawValue) -> \(plan)"
    }

    static func concurrent(_ action: Action) -> String {
        "admission/restart/\(action.rawValue) -> disjoint services complete independently"
    }

    static func shared(_ action: Action) -> String {
        "sharing/\(action.rawValue) -> same result, one execution"
    }

    static func confirmation(_ attempt: Int) -> String {
        "timer/confirmation/\(attempt) -> \(attempt <= 3 ? "confirmed" : "manual")"
    }

    static func allocation(_ attempt: Int) -> String {
        "timer/host/\(attempt) -> \(attempt <= 2 ? "allocated" : "manual")"
    }

    static func policy(_ policy: RestartPolicy, sent: Bool?) -> String {
        let path = sent.map { $0 ? "dispatched" : "requested" } ?? "lostReply"
        let retry = sent == false || policy == .always || policy == .unlessStopped
        return "policy/\(path)/\(policy.text) -> \(retry ? "start" : "hold")"
    }

    static func pair(_ inputs: [LifecycleModel.Input]) -> String {
        "pair/" + inputs.map(transition).joined(separator: " then ")
    }

    static func atomicity(_ cut: AtomicBoundary) -> String {
        "atomicity/\(cut.rawValue) -> \(cut == .afterCommit ? "new" : "old")"
    }
    static func transition(_ input: LifecycleModel.Input) -> String {
        "transition/\(input.state)/\(input.event) -> \(input.destination?.rawValue ?? "reject")"
    }

    static func network(_ scenario: NetworkFailure) -> String {
        let id = "\(scenario.boundary)/\(scenario.timing)/\(scenario.recovery)"
        return "network/\(id) -> committed=\(scenario.committed) recover=1 idempotent=true"
    }

    static func recovery(_ scenario: RecoveryScenario) -> String {
        "recovery/\(scenario.id) -> \(scenario.outcome) recover=1 idempotent=true"
    }

    static func repeatedStop(_ scenario: RecoveryScenario) -> String {
        "boundary/executed/retryStop/\(scenario.id) -> settle outstanding effects exactly once"
    }

    static func crash(_ scenario: CrashScenario) -> String {
        "crash/\(scenario.id) -> removed=\(scenario.removesDisk) recover=1 idempotent=true"
    }

    static func commit(_ scenario: CommitScenario) -> [String] {
        let id = "\(scenario.fault)/\(scenario.order)/\(scenario.exit)/foreground=\(scenario.foreground)"
        var prefix = [CommitScenario.Step]()
        return scenario.steps.map { step in
            prefix.append(step)
            let count = scenario.expectedLaunches(after: prefix)
            return "commit/\(id)/\(step) -> launch=\(count) stopped=\(scenario.shouldStop(after: prefix))"
        }
    }
}


func verificationScope() -> [String] {
    var rules =
        LifecycleModel.inputs.map(Evidence.transition)
        + CommitScenario.required.flatMap(Evidence.commit)
        + NetworkFailure.required.map(Evidence.network)
        + RecoveryScenario.required.map(Evidence.recovery)
        + CrashScenario.required.map(Evidence.crash)
    rules += ["index", "column", "nonunique", "extra"].map { "boundary/constructed/storage/layout/\($0)" }
    rules += [false, true].map { "boundary/executed/storage/movedCopy/foreign=\($0)" }
    rules += [0, 32].map { "boundary/constructed/storage/configPrefix/\($0)" }
    rules += [1, 2].map { "boundary/constructed/storage/releasedProject/\($0)" }
    rules += ResourceMutation.allCases.map(\.rule)
    rules += AbortTrace.required.map(\.rule)
    rules += [
        "manualStopIntegrity", "purgeIdentity", "configurationDigest", "explicitRetry", "foregroundStop",
        "retainedSubnets", "partialStop", "acceptedInterrupt", "imageRetry", "unknownStaging",
    ].map { "boundary/executed/continuity/\($0)" }
    for cut in IndependentLaunchCut.allCases {
        for stop in [false, true] {
            rules.append("boundary/executed/independent/\(cut.rawValue)/stop=\(stop)")
        }
    }
    rules += [
        "deadline", "incarnation", "project", "action", "receipt", "attempt", "generationProject",
        "generationReason", "generationSource",
    ].map {
        "boundary/executed/terminal/\($0)"
    }
    rules += [
        "boundary/executed/operation/emptyPending",
        "boundary/executed/admission/concurrentUp",
        "boundary/executed/admission/writerLifetime",
        "boundary/executed/continuation/declaration",
        "boundary/executed/continuation/vacantDeclaration",
        "boundary/executed/continuation/status",
        "boundary/executed/continuation/localCommit",
        "boundary/executed/continuation/committedChange",
        "boundary/executed/continuation/up/true",
        "boundary/executed/continuation/up/false",
        "boundary/executed/hostRecovery/exhaustedShutdownStart",
        "boundary/executed/hostRecovery/explicitSubset",
        "boundary/constructed/continuation/allocationReset",
        "boundary/executed/network/hosts/deferredDetach",
        "boundary/executed/convergence/reservation/app/true/true",
        "boundary/executed/convergence/reservation/app/true/false",
        "boundary/executed/convergence/reservation/app/false/true",
        "boundary/executed/convergence/reservation/app/false/false",
        "boundary/executed/convergence/reservation/db/true/true",
        "boundary/executed/convergence/reservation/db/true/false",
        "boundary/executed/convergence/reservation/db/false/true",
        "boundary/executed/convergence/reservation/db/false/false",
        "boundary/executed/network/hosts/secondDeparture",
        "boundary/executed/hostRecovery/delayedShutdownResult",
        "boundary/executed/continuity/localSession",
        "boundary/executed/continuity/unpack/true",
        "boundary/executed/continuity/unpack/false",
        "boundary/executed/continuity/interfaceRead",
        "boundary/executed/exit/publication after exit saved",
        "boundary/executed/exit/publication after immediate exit",
        "boundary/executed/exit/stop before exit saved",
        "boundary/executed/exit/removed dependency before stop",
        "boundary/executed/continuity/expiredPolicyAdmission/beforeTransfer",
        "boundary/executed/continuity/logLinks",
        "boundary/executed/continuity/observedExit/false",
        "boundary/executed/continuity/observedExit/true",
        "boundary/executed/continuity/peerOnly/false/false",
        "boundary/executed/continuity/peerOnly/false/true",
        "boundary/executed/continuity/peerOnly/true/false",
        "boundary/executed/continuity/peerOnly/true/true",
        "boundary/executed/continuity/detachedDisk",
        "boundary/constructed/continuity/rootfsLayers",
        "boundary/constructed/continuity/allocationWindow",
        "boundary/constructed/continuity/transferWindow",
        "boundary/constructed/continuity/transferStop",
        "boundary/executed/launchClaim/allocation/concurrent",
        "boundary/executed/continuity/stopBeforeAllocation/false",
        "boundary/executed/continuity/stopBeforeAllocation/true",
        "boundary/executed/continuity/expiredPolicyAdmission",
        "boundary/executed/continuity/expiredDelivery",
        "boundary/executed/continuity/receiptDuringOutage",
        "boundary/executed/continuity/admissionWindow",
        "boundary/executed/continuity/admissionQueue/true",
        "boundary/executed/continuity/admissionQueue/false",
        "boundary/executed/admission/competing/start",
        "boundary/executed/convergence/candidateObserver/competing",
        "boundary/executed/handoff/competing",
        "boundary/executed/activation/competing",
        "boundary/executed/metadata/writerScope",
        "boundary/executed/execution/retiring/start",
        "boundary/executed/execution/retiring/up",
        "boundary/executed/execution/beforeDecision",
        "boundary/executed/execution/changedGeneration",
        "compiler/executionObservation",
        "boundary/executed/execution/retainedDelivery",
        "boundary/executed/continuity/lateExitReply",
        "boundary/constructed/execution/stopAuthority",
        "boundary/constructed/execution/residentOwner",
        "boundary/constructed/execution/foreignStopWriter",
        "boundary/constructed/execution/foreignStopTarget",
        "boundary/constructed/execution/missingDelivery",
        "boundary/constructed/execution/stopOrder",
        "boundary/constructed/execution/obsoleteRemoval",
        "boundary/constructed/execution/failedStopOrder",
        "boundary/constructed/execution/removalOrder",
        "boundary/constructed/execution/removalOrder/prior",
        "boundary/executed/execution/withdrawnGroup/prior",
        "boundary/constructed/execution/oldStopFailure",
        "boundary/constructed/execution/removalAttempt/true",
        "boundary/constructed/execution/removalAttempt/false",
        "boundary/constructed/execution/inactiveStop",
        "boundary/constructed/execution/expiredSelection",
        "boundary/executed/execution/dependentStop",
        "boundary/executed/execution/unsavedStop/false",
        "boundary/executed/execution/unsavedStop/true",
        "boundary/executed/execution/previousStop/false",
        "boundary/executed/execution/previousStop/true",
        "boundary/executed/execution/reviewOrder/stop",
        "boundary/executed/execution/reviewOrder/down",
        "boundary/executed/execution/downSelection",
        "boundary/executed/execution/firstRemovalFence",
        "boundary/executed/execution/withdrawnGroup",
        "boundary/executed/execution/removalOrder/priorStop",
        "boundary/executed/execution/removalOrder/stopWrite",
        "boundary/executed/execution/removalOrder/dependentWrite",
        "boundary/executed/execution/removalOrder/commit",
        "boundary/executed/execution/shutdown",
        "boundary/executed/execution/shutdownOrder/down",
        "boundary/executed/execution/shutdownOrder/stop",
        "boundary/executed/execution/stopSelection/all",
        "boundary/executed/execution/stopSelection/partial",
        "boundary/executed/execution/stoppedExit/saved",
        "boundary/executed/execution/stoppedExit/retried",
        "boundary/executed/execution/exitBeforePublication",
        "boundary/executed/system/stopExclusive",
        "boundary/executed/reply/disconnect/verified=false",
        "boundary/executed/reply/disconnect/verified=true",
        "boundary/executed/continuity/emptyHome",
        "boundary/executed/persistence/indexedStorage/missingDisk",
        "boundary/executed/persistence/indexedStorage/replacedDisk",
        "boundary/executed/persistence/indexedStorage/missingConfiguration",
        "boundary/executed/persistence/indexedStorage/missingDirectory",
        "boundary/executed/continuity/standaloneDown",
        "boundary/executed/continuity/stopWaiter",
        "boundary/executed/continuity/emptyLayout",
        "boundary/constructed/continuity/legacyHandoff/true",
        "boundary/constructed/continuity/legacyHandoff/false",
        "boundary/executed/continuity/firstUp/standalone",
        "boundary/executed/continuity/firstUp/project",
        "boundary/executed/continuity/firstUp/compose",
        "boundary/executed/continuity/firstUp/foreground",
        "boundary/executed/continuity/firstUp/scanned",
        "boundary/executed/continuity/firstUp/offline",
        "boundary/executed/continuity/firstUp/changed",
        "boundary/executed/continuity/firstUp/builder",
        "boundary/executed/continuity/finalNotice/scan",
        "boundary/executed/continuity/finalNotice/beforeUp",
        "boundary/executed/continuity/finalNotice/replaced",
        "boundary/executed/continuity/finalNotice/unknown",
        "boundary/executed/continuity/firstUp/concurrent",
        "boundary/executed/continuity/firstUp/unspent",
        "boundary/constructed/continuity/firstUp/storage",
        "boundary/executed/continuity/emptyHomeInventory",
        "boundary/executed/continuity/expiredPolicyAdmission/inspection/1",
        "boundary/executed/continuity/expiredPolicyAdmission/inspection/2",
        "boundary/executed/continuity/expiredPolicyAdmission/inspection/3",
        "boundary/executed/continuity/emptyShutdown",
        "boundary/executed/continuity/retiredName/crash",
        "boundary/executed/continuity/retiredName/exhaustedAfterRemoval",
        "boundary/executed/continuity/newGeneration/start",
        "boundary/executed/continuity/newGeneration/restart",
        "boundary/executed/continuity/retiredName/firstShutdown",
        "boundary/executed/continuity/retiredName/repeatedShutdown",
        "boundary/executed/continuity/emptyShutdownDelayed",
        "boundary/executed/continuity/emptyShutdown/lastAttempt/false",
        "boundary/executed/continuity/emptyShutdown/lastAttempt/true",
        "boundary/executed/continuity/emptyShutdown/replaced/false",
        "boundary/executed/continuity/emptyShutdown/replaced/true",
        "boundary/executed/continuity/stopAfterWithdrawal",
        "boundary/executed/continuity/decisionAfterRestart/true",
        "boundary/executed/continuity/decisionAfterRestart/false",
        "boundary/executed/continuity/policyTransfer/true",
        "boundary/executed/continuity/policyTransfer/false",
        "boundary/executed/continuity/changedUnselected",
        "boundary/executed/continuity/decisionAfterReplacement",
        "boundary/executed/continuation/retiringLease",
        "boundary/executed/continuation/driverDisk/true",
        "boundary/executed/continuation/driverDisk/false",
        "boundary/executed/continuation/changedUp/true",
        "boundary/executed/continuation/changedUp/false",
        "boundary/executed/continuation/preparedAbort",
        "boundary/executed/continuity/foregroundContinuation/normal",
        "boundary/executed/continuity/foregroundContinuation/deadline",
        "boundary/executed/continuity/foregroundContinuation/recovered",
        "compiler/continuityAuthority",
        "boundary/executed/continuity/foregroundIdentity",
        "boundary/executed/dependency/notice",
        "boundary/executed/dependency/rediscovery",
        "boundary/executed/dependency/publication",
        "boundary/executed/launchClaim/registeredUp/exit=true",
        "boundary/executed/launchClaim/registeredUp/exit=false",
        "compiler/candidateLaunch",
        "compiler/publicationAuthority",
        "boundary/executed/operation/stopReplay/replaced=false",
        "boundary/executed/operation/stopReplay/replaced=true",
        "boundary/executed/operation/restartClosure/selectedAncestor",
        "boundary/executed/operation/restartClosure/selectedDirect",
        "boundary/executed/operation/restartClosure/multiple",
        "boundary/executed/operation/restartClosure/rediscovered",
        "boundary/executed/operation/restartClosure/replaced=false",
        "boundary/executed/operation/restartClosure/replaced=true",
        "boundary/constructed/launchClaim/withdrawal",
        "boundary/constructed/launchClaim/missingIntent",
        "boundary/constructed/launchClaim/reservedDependency/exit=true",
        "boundary/constructed/launchClaim/reservedDependency/exit=false",
        "compiler/actualEndpoint",
        "compiler/networkReviewAuthority",
        "boundary/constructed/admission/stopBeforeDelivery",
        "boundary/constructed/admission/stopReviewClaim",
        "boundary/executed/inventory/builder",
        "boundary/executed/inventory/open",
        "boundary/executed/inventory/dependency/false",
        "boundary/executed/inventory/dependency/true",
        "boundary/constructed/inventory/disjoint",
        "boundary/constructed/inventory/builderGeneration",
        "boundary/constructed/inventory/incomplete",
        "boundary/constructed/inventory/withdrawing",
        "compiler/durableInventory",
        "compiler/imageDelivery",
        "boundary/executed/inventory/nextWorker",
        "boundary/constructed/inventory/sharedRemoval",
        "boundary/constructed/inventory/retiredTicket",
        "boundary/constructed/inventory/logs/1",
        "boundary/constructed/inventory/logs/2",
        "boundary/executed/inventory/dependencyWithCache/false",
        "boundary/executed/inventory/dependencyWithCache/true",
        "boundary/executed/inventory/mixed/true",
        "boundary/executed/inventory/mixed/false",
        "boundary/constructed/inventory/earlyImage",
        "boundary/executed/inventory/partialSupersession",
        "compiler/commandRegistry",
        "compiler/resourceDecisions",
        "compiler/recoveryOrigin",
        "boundary/constructed/authority/ownerChoices",
        "boundary/executed/admission/withdrawalOwner",
        "boundary/executed/admission/withdrawalExpiry",
        "boundary/executed/continuity/decisionAndShutdown",
        "boundary/executed/continuity/offlinePublication",
        "boundary/executed/continuity/withdrawalAndShutdown",
        "boundary/constructed/admission/withdrawalHostRetry",
        "boundary/executed/admission/withdrawalAlreadyApplied",
        "boundary/constructed/admission/proposedReceipt/false",
        "boundary/constructed/admission/proposedReceipt/true",
        "boundary/constructed/admission/withdrawalReceipt/true",
        "boundary/constructed/admission/withdrawalReceipt/false",
        "boundary/executed/network/missingAbortOwner",
        "boundary/executed/network/retiredRegistration",
        "boundary/executed/convergence/retirementWindow",
        "boundary/executed/convergence/policyCount",
        "boundary/executed/convergence/independentDetach",
        "boundary/executed/convergence/independentDetachMember",
        "boundary/executed/convergence/stagedCount",
        "boundary/executed/convergence/closedQueue",
        "boundary/executed/convergence/foregroundReturnBudget",
        "boundary/executed/network/delayedPool",
        "boundary/executed/network/fixedPool",
        "boundary/constructed/unverifiedOutcome/failed",
        "boundary/constructed/unverifiedOutcome/superseded",
        "boundary/executed/convergence/independentMember",
        "boundary/executed/hostRecovery/inheritedAfterExhaustion",
        "boundary/executed/hostRecovery/emptyShutdown",
        "boundary/executed/hostRecovery/knownProjectOrphan",
        "boundary/executed/hostRecovery/independentShutdown",
        "boundary/executed/cleanupBudget/commandSurvey",
        "boundary/executed/cleanupBudget/down/true",
        "boundary/executed/cleanupBudget/down/false",
        "boundary/executed/hostRecovery/exhaustedShutdown",
        "boundary/executed/hostRecovery/remoteInventory",
        "boundary/executed/admission/leaseBeforePrepare",
        "boundary/executed/operation/retiredWork",
        "boundary/executed/allocation/missingDeadline",
        "boundary/executed/allocation/missingAttempt",
        "boundary/executed/allocation/changedAttempt",
        "boundary/executed/operation/unverifiedReceipt",
        "boundary/executed/storage/missingLogManifest",
        "boundary/executed/network/abandonedPrepare",
        "boundary/executed/claimAbort/before",
        "boundary/executed/claimAbort/after",
        "boundary/executed/network/lostWindow/false",
        "boundary/executed/network/lostWindow/true",
        "boundary/executed/network/lostAbortWindow",
        "boundary/executed/network/lostCommitWindow",
        "boundary/executed/network/commitDuringSurvey",
        "boundary/executed/admission/reverseStopFailure",
        "boundary/executed/admission/peerDependency/start",
        "boundary/executed/admission/peerDependency/restart",
        "boundary/executed/network/missingAbortTarget",
    ]
    rules += [
        "boundary/executed/convergence/foregroundStopOwnership",
        "boundary/executed/convergence/localStopExitReturn/replaced=false",
        "boundary/executed/convergence/localStopExitReturn/replaced=true",
        "boundary/executed/convergence/stopExitReturn/replaced=false",
        "boundary/executed/convergence/stopExitReturn/replaced=true",
        "boundary/executed/convergence/foregroundOwnerLoss",
        "boundary/executed/convergence/inventoryIdentity",
        "boundary/executed/convergence/retirementScan",
        "boundary/executed/convergence/withdrawMaterialization",
        "boundary/executed/convergence/parallelPreparation/lost=false",
        "boundary/executed/convergence/parallelPreparation/lost=true",
        "boundary/executed/convergence/emptyReceipt",
        "boundary/executed/convergence/emptyRollback",
        "boundary/executed/convergence/imageClaim",
        "compiler/memberPorts",
        "compiler/assignedProject",
        "boundary/executed/catalog/overlap",
        "boundary/executed/withdrawal/owner",
        "boundary/executed/operation/imageTime",
        "boundary/executed/operation/readerScan",
        "boundary/executed/operation/independentDelivery",
        "boundary/executed/operation/waitRegistration",
        "boundary/executed/operation/removalReceipt/completed=false",
        "boundary/executed/operation/removalReceipt/completed=true",
        "boundary/executed/convergence/inventoryIndependence",
        "boundary/executed/convergence/inventorySiblingIndependence",
        "boundary/executed/convergence/foregroundResult/failure=false",
        "boundary/executed/convergence/foregroundResult/failure=true",
        "boundary/executed/convergence/exclusionRetry",
        "boundary/executed/network/lateExclusion",
        "boundary/executed/network/inspectionReuse",
        "boundary/executed/network/inspectionClose/true",
        "boundary/executed/network/inspectionClose/false",
        "boundary/executed/withdrawal/transferred/true",
        "boundary/executed/withdrawal/transferred/false",
        "compiler/diskAndNetworkDelivery",
        "boundary/executed/network/coldReviewLive",
        "boundary/executed/network/absentObservation",
        "boundary/executed/network/startupAbsence",
        "boundary/executed/foreground/replyOwner",
        "boundary/executed/hostRecovery/originalBinding",
        "boundary/executed/catalog/activeReader",
        "boundary/constructed/withdrawal/diskOpen",
        "boundary/constructed/catalog/registeredDisk",
        "boundary/executed/catalog/physicalDelivery",
        "boundary/executed/catalog/missingPeer",
        "boundary/constructed/inventory/writingDisk",
        "boundary/executed/inventory/busySource",
        "boundary/executed/storage/stopDuringCleanup",
        "boundary/constructed/migration/partial/rootfs.ext4",
        "boundary/constructed/migration/partial/stdout.log",
        "boundary/constructed/migration/partial/stderr.log",
        "boundary/constructed/convergence/waitGraph",
        "boundary/constructed/convergence/restorationWaitGraph",
        "boundary/executed/convergence/replayMissedWakeups",
    ]
    rules += [false, true].map { "boundary/executed/convergence/everyCommit/liveNetwork=\($0)" }
    rules += [false, true].map { "boundary/executed/convergence/dependentRequest/liveNetwork=\($0)" }
    rules += (0...16).map { "boundary/executed/convergence/replaceWriter/\($0)" }
    rules += (0...16).map { "boundary/executed/convergence/replaceWriter/\($0)/liveNetwork" }
    rules += ["preparing", "committed", "beforePublication", "deleting"].map {
        "boundary/executed/projectPublication/crash/\($0)/liveNetwork"
    }
    rules.append("boundary/constructed/launchClaim/combinedWait")
    rules.append("boundary/constructed/launchAggregate/threeVerdicts")
    rules += (0..<256).map { "boundary/constructed/launchConditions/\($0)" }
    rules += [
        "boundary/constructed/launchClaim/reserve/stopAgain=false",
        "boundary/constructed/launchClaim/reserve/stopAgain=true",
        "boundary/executed/convergence/diskReadiness/true",
        "boundary/executed/convergence/diskReadiness/false",
        "boundary/executed/convergence/independentOwners",
        "boundary/executed/convergence/acceptedWriterDeath",
        "boundary/executed/convergence/independentDiskWait",
        "boundary/executed/convergence/independentStop",
        "boundary/executed/convergence/independentRemoval",
        "boundary/executed/convergence/independentPool",
        "boundary/executed/convergence/independentWakeup",
        "boundary/executed/network/hosts/lateActivation",
        "boundary/executed/network/hosts/replacedRecipient",
        "boundary/executed/network/hosts/activation/success",
        "boundary/executed/network/hosts/activation/fileFailure",
        "boundary/executed/network/hosts/activation/processFailure",
        "boundary/executed/network/hosts/activation/removalFailure",
        "boundary/executed/admission/foregroundSubset",
        "boundary/executed/convergence/missingStoppedOwner",
        "boundary/executed/persistence/retryWindow",
        "boundary/executed/persistence/directoryDependencies",
        "boundary/executed/persistence/noticeIsolation",
        "boundary/executed/convergence/stopRetryOrder",
        "boundary/executed/convergence/stopObservation",
        "boundary/executed/convergence/inactiveObservation",
        "boundary/executed/operation/vacantDownAdmission",
        "boundary/executed/operation/rejectedSurveyRetry",
        "boundary/executed/operation/ownedImageRemoval",
        "boundary/executed/admission/detached/start",
        "boundary/executed/admission/detached/restart",
        "boundary/executed/admission/vacant/start",
        "boundary/executed/admission/vacant/up",
        "boundary/executed/admission/partialStart",
        "boundary/executed/admission/classification/true",
        "boundary/executed/admission/classification/false",
        "compiler/memberEvidence",
        "boundary/executed/convergence/observationOwner",
        "boundary/executed/convergence/launchWaitDeadline",
        "boundary/constructed/launchClaim/waitIdentity",
        "boundary/executed/convergence/candidateObserver/cancel=false",
        "boundary/executed/convergence/candidateObserver/cancel=true",
        "boundary/executed/hostRecovery/busy -> independent services",
        "boundary/executed/convergence/foregroundReadFailure",
        "boundary/executed/convergence/foregroundReceiptRepair",
        "boundary/executed/hostRecovery/localHandoff/true",
        "boundary/executed/hostRecovery/lateSession",
        "boundary/executed/hostRecovery/mixedUp",
        "boundary/executed/hostRecovery/coldStop/true",
        "boundary/executed/hostRecovery/coldStop/false",
        "boundary/executed/hostRecovery/localHandoff/false",
        "boundary/executed/convergence/stopResultSurvivesFailedLeaseTransfer",
        "boundary/executed/convergence/unsavedStopRetriesLiveVM",
        "boundary/executed/convergence/localPublicationWithExhaustedCommit",
        "boundary/executed/admission/lostRequest",
        "boundary/executed/admission/imageJournal/false",
        "boundary/executed/admission/imageJournal/true",
        "boundary/executed/admission/groupStop/true",
        "boundary/executed/admission/groupStop/false",
        "boundary/executed/admission/retryRelease/false",
        "boundary/executed/admission/retryRelease/true",
        "boundary/constructed/admission/grantGeneration",
        "boundary/executed/operation/reusedDelivery",
        "boundary/executed/admission/changedHeader",
        "boundary/executed/admission/groupStop/vacant",
        "boundary/executed/admission/failedInterrupt",
        "boundary/executed/admission/receiptOwner/true",
        "boundary/executed/admission/receiptOwner/false",
        "boundary/executed/retirement/lateExit/false",
        "boundary/executed/retirement/lateExit/true",
        "boundary/executed/launch/retiringDependency/up",
        "boundary/executed/launch/retiringDependency/restart",
        "boundary/executed/retirement/stopReplay/stop",
        "boundary/executed/retirement/stopReplay/down",
        "boundary/executed/retirement/unobservedReplacement",
        "boundary/executed/retirement/releaseBeforePeer",
        "boundary/executed/admission/attachedPeer",
        "boundary/executed/admission/vacantPeer/start",
        "boundary/executed/admission/vacantPeer/restart",
        "boundary/executed/admission/localDecision",
        "boundary/executed/allocation/finalReply",
        "boundary/executed/allocation/dependencyBudget",
        "boundary/executed/operation/missingRelease",
        "boundary/executed/admission/expiredInterrupt",
        "boundary/executed/publication/inherited/false/false",
        "boundary/executed/publication/inherited/false/true",
        "boundary/executed/publication/inherited/true/false",
        "boundary/executed/publication/inherited/true/true",
        "boundary/executed/network/hosts/false",
        "boundary/executed/network/hosts/true",
        "boundary/executed/storage/missingStop",
        "boundary/executed/storage/logIdentity/true",
        "boundary/executed/storage/logIdentity/false",
        "boundary/executed/storage/missingRetirement",
        "boundary/executed/recovery/coldAdmission",
        "boundary/executed/recovery/coldRead",
        "boundary/executed/retirement/afterStop",
        "boundary/executed/recovery/abandonedImage",
        "boundary/executed/recovery/abandonedRestoration",
        "boundary/constructed/recovery/unconfirmedCompletion",
        "boundary/constructed/recovery/frozenStartup",
        "boundary/executed/convergence/localPublicationWithExhaustedCommit/cold",
        "boundary/executed/convergence/localWithdrawalWithExhaustedCommit/cold",
        "boundary/executed/convergence/localWithdrawalWithExhaustedCommit",
        "boundary/executed/admission/staleStopHead",
        "boundary/executed/declarationWait/rediscovery",
        "boundary/executed/operation/foregroundEvidence",
        "compiler/intakeBoundaries",
        "boundary/executed/activation/independentAdoption",
        "boundary/executed/retirement/retainedExit",
        "boundary/executed/convergence/sharedDefinition",
        "boundary/executed/convergence/guestInterfaceOrder",
        "boundary/executed/convergence/independentDiskTimeout",
        "boundary/executed/convergence/independentReply/start",
        "boundary/executed/convergence/independentReply/restart",
        "boundary/executed/convergence/receiptProjection",
        "boundary/executed/convergence/foregroundSettlement",
        "boundary/executed/convergence/atomicSelection",
        "boundary/executed/convergence/withdrawalFence",
        "boundary/executed/convergence/rediscoverWithdrawal",
        "boundary/executed/convergence/interruptLaunch/up",
        "boundary/executed/convergence/interruptLaunch/start",
        "boundary/executed/convergence/stopBeforeAdmission/alarm=false",
        "boundary/executed/convergence/stopBeforeAdmission/alarm=true",
        "boundary/executed/convergence/eachDeliveryCanBeRebuiltFromTheJournal",
        "boundary/executed/convergence/suspendedMemberCannotKeepAnotherMembersMutationSlot",
        "boundary/executed/convergence/stopResultFollowsTheReleaseOfItsOwnAllocation",
        "boundary/executed/convergence/followAfterDown/true",
        "boundary/executed/convergence/followAfterDown/false",
        "boundary/executed/convergence/withdrawalAfterDelete/1",
        "boundary/executed/convergence/withdrawalAfterDelete/2",
        "boundary/executed/convergence/migratingForeignKey",
        "boundary/executed/convergence/staleRunningDependency",
        "boundary/executed/convergence/resumeRestart/stop=false",
        "boundary/executed/convergence/resumeRestart/stop=true",
        "boundary/executed/convergence/delayedWithdrawal/true",
        "boundary/executed/convergence/delayedWithdrawal/false",
        "boundary/executed/convergence/unpublishedDependency",
        "boundary/executed/convergence/startupCommitOffline",
        "boundary/executed/convergence/mixedRestartResults",
        "boundary/executed/convergence/stagingWriteIsRetryable",
        "boundary/executed/convergence/unknownDiskIsLocal",
        "boundary/executed/convergence/resultSurvivesReplacement",
        "boundary/executed/convergence/settlesADeferredResult",
        "boundary/constructed/convergence/owners",
        "boundary/constructed/convergence/scope",
        "boundary/constructed/operation/receiptMatrix",
        "boundary/executed/remoteAbort/expiredReservation",
        "boundary/executed/hostRecovery/unclassified/true",
        "boundary/executed/hostRecovery/unclassified/false",
        "boundary/constructed/projectPublication/receipt",
        "boundary/executed/projectPublication/receipt/missing",
        "boundary/executed/projectPublication/receipt/project",
        "boundary/executed/projectPublication/receipt/reason",
        "boundary/executed/projectPublication/receipt/source",
        "boundary/executed/projectPublication/receipt/role",
        "boundary/executed/projectPublication/crash/preparing",
        "boundary/executed/projectPublication/crash/committed",
        "boundary/executed/projectPublication/crash/beforePublication",
        "boundary/executed/projectPublication/crash/deleting",
        "boundary/executed/projectPublication/attachment/clientFirst=false",
        "boundary/executed/projectPublication/attachment/clientFirst=true",
        "boundary/executed/projectPublication/repair/generation",
        "boundary/executed/projectPublication/repair/index",
        "boundary/executed/projectPublication/repair/role",
        "boundary/executed/projectPublication/repair/checkpoint",
        "boundary/executed/projectPublication/repair/write",
        "boundary/executed/projectPublication/repair/reverted",
        "boundary/executed/projectPublication/repair/missingOrigin",
        "boundary/constructed/continuity/postponeReadback/1",
        "boundary/constructed/continuity/exitBeforeShutdown/true",
        "boundary/constructed/continuity/exitBeforeShutdown/false",
        "boundary/constructed/continuity/postponeReadback/2",
        "boundary/executed/continuity/unattachedRange",
        "boundary/executed/admission/overlappingStops",
        "boundary/constructed/launchClaim/recheck",
        "boundary/constructed/reclamation/staging/replaced=true",
        "boundary/constructed/reclamation/staging/replaced=false",
        "boundary/constructed/reclamation/publication",
        "boundary/executed/reclamation/staging/foreign",
        "boundary/constructed/reclamation/diskOperation",
        "boundary/constructed/reclamation/subnetOwner",
        "boundary/executed/convergence/publishedMembership",
        "boundary/executed/reclamation/transferred/lost=true",
        "boundary/executed/reclamation/transferred/lost=false",
        "boundary/executed/reclamation/confirmation/lost=true",
        "boundary/executed/reclamation/confirmation/lost=false",
        "boundary/executed/reclamation/allocation",
        "boundary/executed/reclamation/isolation/detached=true",
        "boundary/executed/reclamation/isolation/detached=false",
        "boundary/constructed/launchClaim/reservationAbsence",
        "boundary/constructed/launchClaim/refundRetry",
        "boundary/constructed/launchClaim/daemonGeneration",
        "boundary/constructed/launchClaim/unknownPolicy",
        "boundary/executed/launchClaim/stopDeadline/29",
        "boundary/executed/launchClaim/stopDeadline/30",
        "boundary/executed/launchClaim/stopDeadline/31",
        "boundary/executed/launchClaim/shutdownDependencyWait",
        "boundary/constructed/launchClaim/stop",
        "boundary/constructed/launchClaim/postponed",
        "boundary/executed/launchClaim/runningDependency",
        "boundary/executed/launchClaim/dependencyWake",
        "boundary/executed/launchClaim/dependencyWakeDuringOutage",
        "boundary/executed/launchClaim/allocation/stop=false",
        "boundary/executed/launchClaim/allocation/stop=true",
        "compiler/packageAccess", "compiler/completionEvidence", "compiler/admission",
        "boundary/executed/resource/01-inspection",
        "boundary/executed/resource/06-retiredNetwork",
        "boundary/constructed/resource/07-registeredDisk",
        "boundary/constructed/resource/08-corruptLease",
        "boundary/constructed/resource/01-decision",
        "boundary/constructed/resource/01-missingDispatch",
        "boundary/constructed/resource/01-successor",
        "boundary/executed/resource/01-late",
        "boundary/constructed/resource/01-set",
        "boundary/constructed/admission/sharing generation",
        "boundary/executed/admission/lateRepairCannotAdoptAnotherTransaction",
        "boundary/executed/admission/queuedLaunchExpiresWithoutReleasingTheHolder",
        "boundary/constructed/shutdown -> expire prior attempt",
        "boundary/constructed/operation -> match project and decision",
        "boundary/constructed/image removal -> preserve newer work",
        "boundary/executed/application -> listener and lifecycle",
        "boundary/constructed/log selection -> bound stop targets",
    ]
    for option in [false, true] {
        rules += [
            "boundary/executed/resource/02-residualLease/confirmation=\(option)",
            "boundary/executed/resource/03-coldRestore/oldLease=\(option)",
            "boundary/executed/resource/04-dependency/loseRelease=\(option)",
            "boundary/executed/resource/05-cleanupBudget/cancelling=\(option)",
            "boundary/executed/resource/09-backoff/cancel=\(option)",
            "boundary/constructed/resource/01-stale/confirmed=\(option)",
            "boundary/executed/admission/staleStartPreservesReplacementRetry/surveyFails=\(option)",
            "boundary/executed/admission/startCannotLoseDependencyIdentity/recreate=\(option)",
            "boundary/executed/admission/foregroundStopRevokesEarlierLaunch/writerFailure=\(option)",
            "boundary/executed/admission/expiredSurveyCannotStartRepair/failure=\(option)",
            "boundary/executed/admission/recoveryWait/expired=\(option)",
        ]
    }
    rules += ["beforeDecision", "lostCommitReply", "published"].map {
        "boundary/executed/admission/batch/\($0)"
    }
    rules += [
        "boundary/executed/ownership/reuse before move",
        "boundary/constructed/ownership/foreign keys",
    ]
    for moved in [false, true] {
        rules += [
            "boundary/executed/ownership/sibling/moved=\(moved)"
        ]
    }
    rules += ["receipt", "binding", "participant", "disk", "decision"].map {
        "boundary/executed/ownership/rollback/\($0)"
    }
    rules += [
        "boundary/executed/exit/foreground waits for save",
        "boundary/executed/exit/independent before publication",
        "boundary/executed/exit/stop before publication",
        "boundary/executed/exit/lease requires reservations",
        "boundary/executed/exit/replay after rollback",
        "boundary/executed/exit/failed handoff",
        "boundary/executed/exit/stale generation",
        "boundary/executed/exit/confirmed before retry",
    ]
    for stop in [false, true] {
        rules.append("boundary/executed/exit/stopFirst=\(stop)")
        rules.append("boundary/executed/exit/queued receipt/shutdown=\(stop)")
        for timing in RecoveryScenario.Timing.allCases {
            rules.append("boundary/executed/exit/shutdown/\(timing)/stop=\(stop)")
        }
    }
    rules += [
        "boundary/executed/publication/scan before enrollment",
        "boundary/executed/publication/complete staging group",
        "boundary/executed/foreground/failed log open",
        "boundary/executed/foreground/preparing/disconnect=false",
        "boundary/executed/foreground/preparing/disconnect=true",
    ]
    for present in [false, true] {
        rules.append("boundary/executed/recovery/unattached/missing=\(present)")
        rules.append("boundary/executed/recovery/damaged/lease=\(present)")
        rules.append("boundary/executed/recovery/commit before reopen/replaced=\(present)")
    }
    rules += [
        "boundary/executed/recovery/partition reconnect",
        "boundary/executed/recovery/fresh observation",
        "boundary/executed/recovery/release authority",
        "boundary/executed/recovery/lost receipt",
    ]
    rules += [false, true].map { "boundary/executed/handoff/last network/sibling=\($0)" }
    rules += ["damagedConfig", "damagedConnected", "replacedLog", "replacedLogDuringRemoval", "pending exit"]
        .map {
            "boundary/executed/handoff/partition/\($0)"
        }
    rules += ["sibling", "missing", "generation"].map {
        "boundary/executed/handoff/foreground/\($0)"
    }
    rules += [
        "partial disconnect", "pending range", "failed retry", "local retry reservation",
        "reservation conflict", "session receipt", "local declaration",
    ].map { "boundary/executed/handoff/\($0)" }
    rules += [
        "restart refused", "restart before dispatch", "missing range receipt",
        "emergency disconnect/missing=false", "emergency disconnect/missing=true",
        "retire before activation",
        "live ranges/copy=false", "live ranges/copy=true", "individual repair",
        "local confirmation", "abort with log", "host retry", "log rollback/up", "log rollback/start",
    ].map { "boundary/executed/reassessment/\($0)" }
    rules.append("boundary/constructed/graph -> reject unknown observations")
    rules += [
        "repeat removal/reopen=false", "repeat removal/reopen=true", "repeat removal/replaced",
        "foreground deadline", "isolated stop", "withdraw after stop", "empty store",
        "old NIC/survivor=false", "old NIC/survivor=true", "history/missing", "history/mismatch",
        "history/budget", "participant mismatch", "exit pending",
    ].map { "boundary/executed/obligation/\($0)" }
    for missing in [false, true] {
        rules += [false, true].map { "boundary/executed/obligation/stop pending/\(missing)/shutdown=\($0)" }
    }
    rules += Evidence.Contract.allCases.map { "compiler/\($0)" }
    rules.append("boundary/executed/restart/unbound -> preserve until routed")
    rules += ["compiler/workGroup", "compiler/lifecycleDeclarations", "compiler/lifecycleBoundary"]
    rules += [
        "compiler/operationProjection", "compiler/launchEntry", "compiler/launchRules",
        "structure/targetDependencies",
        "structure/shippingProducts",
    ]
    rules += ["boundary/executed/integration/sharedDeadline", "boundary/executed/integration/rediscovery"]
    rules += ReleaseHistory.allCases.map(\.rule)
    rules += NoticeEvent.orders.map(NoticeEvent.rule)
    rules.append("boundary/constructed/noticeOrder -> reject undeclared access")
    rules += StorageBoundary.allCases.map(\.rule)
    rules += ActivationBoundary.allCases.map(\.rule)
    rules += CleanupBoundary.allCases.map(\.rule)
    rules += RestartBoundary.allCases.map(\.rule)
    rules += StopHandoffCase.allCases.map(\.rule)
    rules += ScheduleCase.allCases.map(\.rule)
    rules += TargetCase.allCases.map(\.rule)
    rules += InventoryFault.allCases.map(\.rule)
    rules += ObligationScenario.allCases.map(\.rule)
    rules += ObligationScenario.allCases.flatMap(\.invariantRules)
    rules += Incident.allCases.flatMap(\.rules)
    rules += AtomicBoundary.allCases.map(Evidence.atomicity)
    rules += LifecycleModel.adjacent.map(Evidence.pair)
    rules += ShutdownScenario.required.map(\.rule)
    rules += [Action.up, .start, .stop, .down].map(Evidence.shared)
    rules += [Action.start, .restart, .stop].map(Evidence.concurrent)
    rules += TopologyScenario.required.map(\.rule)
    rules += GuestScenario.required.map(\.rule)
    rules += RecoveryBoundary.required.map(\.rule)
    rules += StorageScenario.required.map(\.rule)
    rules += AutomaticAttempt.required.map(\.rule)
    rules += MigrationCrash.required.map(\.rule)
    rules += Interleaving.required.map(\.rule)
    rules += DurableWrite.required.map(\.rule)
    rules += NetworkReplacement.required.map(\.rule)
    rules += StopCrash.required.map(\.rule)
    rules += NetworkInterruption.required.map(\.rule)
    rules += [
        "boundary/constructed/backoff -> 100ms after ten seconds, cap 30s",
        "boundary/constructed/earlyAbort -> no registration",
        "boundary/constructed/exit -> consume once, reject stale dispatch",
        "boundary/constructed/receipts/abort -> acknowledge independently",
        "boundary/constructed/receipts/commit -> acknowledge independently",
        "boundary/constructed/retirement -> isolate substituted disk",
        "boundary/constructed/retirement -> two old disks cannot reach replacement",
        "boundary/executed/builderOrder -> no resurrection or project transaction",
        "boundary/executed/declarationWait/expire=false -> share 30s deadline",
        "boundary/executed/declarationWait/expire=true -> share 30s deadline",
        "boundary/executed/generation -> keep allocation, fence previous attempts",
        "boundary/executed/handoff -> idempotent until superseded",
        "boundary/executed/lostRelease/applied=false -> stopped pending then one launch",
        "boundary/executed/lostRelease/applied=true -> stopped pending then one launch",
        "boundary/executed/lostRelease/applied=false -> retry then one launch",
        "boundary/executed/lostRelease/applied=true -> retry then one launch",
        "boundary/executed/prepareAndStart/commit=false -> preserve independent lease",
        "boundary/executed/prepareAndStart/commit=true -> preserve independent lease",
        "boundary/executed/retryLimit -> stable guest keeps cumulative attempts",
        "boundary/executed/rollbackRetry/start -> restore only for aborted up",
        "boundary/executed/rollbackRetry/up -> restore only for aborted up",
        "boundary/executed/scheduler -> same deadline, independent cancellation",
        "boundary/executed/stopDuringUp -> abort unpublished group",
    ]
    rules.append("boundary/constructed/sharedPool -> no partial allocation while waiting")
    rules += ["before", "after"].map {
        "boundary/constructed/ack/\($0) -> retain decision until delivery is durable"
    }
    rules.append("boundary/executed/migration/mixed -> recover committed members and discard unfinished disk")
    rules.append("boundary/executed/initialUp -> bind once to the first project with disjoint targets")
    rules += RecoveryScenario.repeatedStops.map(Evidence.repeatedStop)
    rules += [
        "boundary/executed/earlyStop -> revoke before admission",
        "boundary/executed/exitHandoff -> publish only after history is durable",
        "boundary/executed/partialColdStart -> detach the verified sibling before acquisition",
        "boundary/executed/invalidReservations -> protect ranges and allow full down",
    ]
    for flag in [false, true] {
        rules += [
            "boundary/executed/retirement/contradiction/id=\(flag) -> preserve assigned disk",
            "boundary/executed/historyRetry/exit=\(flag) -> consume one attempt after repair",
            "boundary/executed/partialDown/moved=\(flag) -> retire only the removed member",
            "boundary/executed/classification/legacy=\(flag) -> preserve independent services",
            "boundary/executed/repairFirst/foreground=\(flag) -> reconcile before command",
        ]
    }
    rules.append("boundary/constructed/retirement/conflictingReceipt -> keep quarantined bytes")
    rules.append("boundary/constructed/graph -> preserve labelled edges and narrow alternatives")
    rules.append("boundary/constructed/graph -> reject incomplete or ambiguous exports")
    rules.append("boundary/constructed/retirement/missingDecision -> no synthetic receipt")
    rules += MigrationBoundary.allCases.map(\.rule)
    rules.append("boundary/executed/rollbackLogs -> retain only committed bytes")
    for flag in [false, true] {
        rules.append("boundary/executed/ownerRetry/cancel=\(flag) -> preserve dependency and lease lifetime")
        rules.append("boundary/constructed/mixedOutcome/reverse=\(flag) -> failure wins, pending retained")
    }
    rules += ["before", "after"].map {
        "boundary/executed/retiredImage/\($0) -> remove tag while cleanup remains"
    }
    rules += ["scheduled", "recorded", "sent", "cancelled"].map {
        "boundary/constructed/automaticCrash/\($0) -> consume each exit at most once"
    }
    rules.append("boundary/executed/detachedUp -> accepted launch survives disconnect")
    rules.append("boundary/executed/stopAfterDecision -> preserve independent participant")
    rules.append("boundary/constructed/decision -> distinguish replacement, missing and conflict")
    rules.append("boundary/executed/recreate -> preserve MAC, reject old allocation authority")
    for flag in [false, true] {
        for fault in ["inspect", "beforeCancellation", "afterCancellation"] {
            rules.append(
                "boundary/executed/delayedPrepare/\(fault)/reconcile=\(flag) -> reject after cleanup"
            )
        }
        rules.append("boundary/executed/cancelRace/journaled=\(flag) -> no provisional owner")
    }
    rules.append("boundary/executed/failedReplacement -> release before returning")
    for pending in [false, true] {
        rules.append("boundary/constructed/downDuringRestart/pending=\(pending) -> no new guest")
    }
    rules.append("boundary/executed/transferLoss -> delay only the affected owner")
    rules += ["before", "after"].map { "boundary/executed/retryWrite/\($0) -> no launch on failed save" }
    rules += [0, 7].map { "boundary/executed/shortGuest/\($0) -> hold until publication" }
    rules.append("boundary/executed/retireBinding -> one transfer, old release rejected")
    rules.append("boundary/executed/downCommit -> retire before network confirmation")
    rules.append("boundary/executed/retiredStatus -> no stale service in ps")
    rules.append("boundary/executed/stopWhileWaiting -> no launch on late resolution")
    rules.append("boundary/constructed/noticeReplacement -> no delivery to successor")
    for peers in [false, true] {
        rules.append("boundary/executed/restoreDemand/peers=\(peers) -> open only shared active networks")
    }
    rules.append("boundary/executed/mixedUp -> preserve running retry history")
    rules += [
        "boundary/executed/delayedAcquire -> stop retains cleanup until fencing",
        "boundary/executed/coldDetach -> no lease survives recreation",
        "boundary/executed/restartDependency -> no orphan after down",
        "boundary/executed/startupHandoff -> repeated startup without extra events",
        "boundary/executed/partialRemoval -> deliver sibling retry once",
        "boundary/constructed/claim -> reject stale identity, generation, network and transaction",
        "boundary/constructed/unregistered -> reject prepare and definition",
        "boundary/constructed/detach -> invalidate earlier observation",
        "boundary/constructed/cancel -> preserve replacement and reject late acquire",
        "boundary/constructed/cleanup -> compare owner and exact work on update",
        "boundary/constructed/handoff -> require complete evidence and exact record",
        "boundary/constructed/restart -> skip before acquisition and preserve independent service",
    ]
    for cut in [
        "beforeAcquire", "afterAcquire", "beforeAdvance", "afterAdvance", "beforeRelease", "afterRelease",
    ] {
        rules.append("boundary/executed/acquisition/\(cut) -> fence and reclaim exactly once")
    }
    for first in [false, true] {
        for remove in [false, true] {
            rules.append(
                "boundary/constructed/retry/expiryFirst=\(first)/remove=\(remove) -> one disposition"
            )
        }
    }
    rules.append("boundary/executed/observation -> preserve handoff budget")
    for command in ["define", "builder"] {
        for timing in ["before", "after"] {
            rules.append("boundary/executed/registration/\(command)/\(timing) -> same registration on retry")
        }
    }
    rules += [
        "boundary/executed/transferLossStop -> recover ownership",
        "boundary/executed/splitOwnership -> recover ownership",
        "boundary/executed/splitOwnership -> retain proof across a failed release retry",
        "boundary/executed/coldRemoval -> recover ownership",
        "boundary/executed/invalidInventory -> recover ownership",
        "boundary/executed/retiredTarget -> recover ownership",
        "boundary/constructed/authorityExpiresOnStop -> enforce ownership",
        "boundary/constructed/transferProofRejectsUnrelatedBinding -> enforce ownership",
        "boundary/constructed/staleJournalCannotOverwriteReplacement -> enforce ownership",
        "boundary/constructed/handoffNeedsRetirementProof -> enforce ownership",
        "boundary/constructed/restorationRejectsDuplicateDelivery -> enforce ownership",
    ]
    for flag in [false, true] {
        rules.append("boundary/executed/restoreLoss/\(flag) -> recover ownership")
        rules.append("boundary/executed/abandonedReuse/\(flag) -> recover ownership")
        for applied in [false, true] {
            rules.append("boundary/executed/hostRetry/\(flag)/\(applied) -> recover ownership")
        }
    }
    rules.append("boundary/executed/cleanupBeforeRestore -> new authorization")
    for cut in ["request", "acceptance"] {
        for action in [Action.start, .stop, .down] {
            rules.append("boundary/executed/allocationWrite/\(cut)/\(action.rawValue) -> recover ownership")
        }
    }
    rules += [
        "boundary/executed/hostRecovery/explicit/start -> respect prior retry",
        "boundary/executed/hostRecovery/explicit/restart -> respect prior retry",
        "boundary/executed/hostRecovery/explicit/up -> respect prior retry",
        "boundary/executed/hostRecovery/dependency/false -> resume admitted owners",
        "boundary/executed/hostRecovery/dependency/true -> resume admitted owners",
        "boundary/executed/hostRecovery/wholeHome -> verify after retry",
        "boundary/executed/hostRecovery/unobserved/stop=true -> resolve only the requested owner",
        "boundary/executed/hostRecovery/unobserved/stop=false -> resolve only the requested owner",
        "boundary/executed/hostRecovery/restartAgain -> supersede unsent request",
        "boundary/executed/hostRecovery/busy -> retry deferred and independent projects",
        "boundary/executed/hostRecovery/damaged -> preserve reserved subnets",
        "boundary/constructed/hostRecovery/schedule -> keep budget and reject stale completion",
        "boundary/executed/hostRecovery/failedLaunch -> restore original deadline",
        "boundary/executed/hostRecovery/damagedSibling -> keep handoff",
        "boundary/constructed/hostRecovery/dispatched -> reject replacement",
    ]
    for flag in [false, true] {
        rules.append("boundary/constructed/failedDefine/automatic=\(flag) -> retire prior lease")
        for action in ["startApp", "restartApp", "startPeer"] {
            rules.append("boundary/executed/preflight/\(action)/busy=\(flag) -> only command may launch")
        }
    }
    for cut in ["oneRead", "unavailable", "exhausted"] {
        rules.append("boundary/executed/verifyAgain/\(cut) -> complete same handoff")
    }
    for action in [Action.start, .stop, .down] {
        rules.append("boundary/executed/exhausted/\(action.rawValue) -> show and clear blocker")
    }
    rules.append("boundary/executed/preflight/exclusions -> reserve without launching")
    rules += LogVerificationScope.rules + RemovalVerificationScope.rules
    rules += CreationVerificationScope.rules + PurgeVerificationScope.rules
    rules += [CreationVerificationScope.mutation, PurgeVerificationScope.mutation]
    rules += [LogVerificationScope.mutation, RemovalVerificationScope.mutation]
    rules += RuntimeVerificationScope.rules + [RuntimeVerificationScope.mutation]
    rules += SessionVerificationScope.rules + AttachmentVerificationScope.rules
    rules += [SessionVerificationScope.mutation, AttachmentVerificationScope.mutation]
    rules += RestartVerificationScope.rules + [RestartVerificationScope.mutation]
    rules += ActivationVerificationScope.rules + [ActivationVerificationScope.mutation]
    rules += StopVerificationScope.rules + [StopVerificationScope.mutation]
    rules += ProjectVerificationScope.rules + [ProjectVerificationScope.mutation]
    rules += DaemonVerificationScope.rules + [DaemonVerificationScope.mutation]
    rules += Evidence.mutations
    rules += ObservationContract.allCases.map(\.rule)
    rules += (1...4).map(Evidence.confirmation)
    rules += (1...3).map(Evidence.allocation)
    for policy in RestartPolicy.examples(limit: 1) {
        rules.append("boundary/executed/afterSubnetFailure/\(policy.text) -> only fresh policy may launch")
    }
    for policy in RestartPolicy.examples() {
        rules.append("boundary/executed/coldStart/\(policy.text) -> preserve stopped reservations")
        rules += [nil, true, false].map { Evidence.policy(policy, sent: $0) }
    }
    for (state, row) in actionExpectations {
        rules += row.map { Evidence.action(state, $0.key, $0.value) }
    }
    return rules.sorted()
}

#if STANDALONE_SCOPE
    @main struct StandaloneScope {
        static func main() {
            var rules = verificationScope()
            if let directory = CommandLine.arguments.dropFirst().first {
                do {
                    rules += try FormalScope.rules(in: URL(fileURLWithPath: directory))
                } catch {
                    FileHandle.standardError.write(Data("Invalid verification scope: \(error)\n".utf8))
                    exit(1)
                }
            }
            print(rules.sorted().joined(separator: "\n"))
        }
    }
#endif
