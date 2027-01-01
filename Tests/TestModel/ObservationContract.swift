package enum Incident: String, Codable, CaseIterable, Sendable {
    case exitFirst, disconnectFirst, invalidIndex, damagedConfig, resetBeforeRestore
    case shutdownDuringRecovery, subnetRelease, orphanBinding, unpublishedLogs
    case builderRetirement, builderCleanupFailure
    case stopDuringUnrelatedUp, subscriberCancellation, interveningMutation, coldParallel, warmParallel
    case missingStopEvidence, invalidMigration, migrationResume, replacementImage, changedOwner
    case resetFence, shutdownFence, interruptedStop, completedStop, remoteOnlyLease, previewTransaction

    package var rules: [String] {
        // The same execution observes hidden logs first and then disk recovery.
        let primary = "regression/\(rawValue)"
        return self == .unpublishedLogs ? [primary, "regression/incompleteCreation"] : [primary]
    }

    package var contract: ObservationContract {
        switch self {
        case .exitFirst, .disconnectFirst: .disconnect
        case .damagedConfig, .invalidIndex: .damagedIndex
        case .resetBeforeRestore: .reset
        case .shutdownDuringRecovery: .closing
        case .subnetRelease: .release
        case .orphanBinding: .orphan
        case .unpublishedLogs: .incompleteCreation
        case .builderRetirement, .builderCleanupFailure: .retiredBuilder
        case .stopDuringUnrelatedUp: .isolatedStop
        case .subscriberCancellation: .cancelledSubscriber
        case .interveningMutation: .intervening
        case .coldParallel, .warmParallel: .parallel
        case .missingStopEvidence: .stopProof
        case .invalidMigration: .badMigration
        case .migrationResume: .migration
        case .replacementImage, .changedOwner: .imageProtection
        case .resetFence, .shutdownFence: .sessionFence
        case .interruptedStop, .completedStop: .batchStop
        case .remoteOnlyLease: .leaseOwner
        case .previewTransaction: .transactionPreview
        }
    }
}

/// These checks are prescribed independently of the trace producer. Each
/// required value must come from the same attempt and the specified phase.
package enum ObservationContract: String, CaseIterable {
    case attempt
    case migrationCrash
    case race
    case durableWrite
    case hostReconnect
    case stopCrash
    case interruption
    case migrationWrites, imageWrites
    case removalCrash, replacement
    case badMigration
    case isolatedStop, cancelledSubscriber, intervening, parallel, stopProof, migration, imageProtection
    case batchStop, leaseOwner, transactionPreview, sessionFence
    case disconnect, damagedIndex, reset, closing, release, orphan, incompleteCreation, retiredBuilder
    case shutdown, crash, topology, guest, confirmation, allocation, restart, lostReply
    case independent, shared, atomicRollback, atomicCommit, receipt, handoff, sibling, diskBudget, concurrent,
        interrupted

    package struct Fact: Equatable, Sendable {
        package let step: String
        package let name: String
        package let value: Int

        package init(_ step: String, _ name: String, _ value: Int) {
            self.step = step
            self.name = name
            self.value = value
        }
    }

    private func bothPasses(_ facts: [String: Int]) -> [Fact] {
        (1...2).flatMap { pass in
            facts.sorted { $0.key < $1.key }.map { Fact("recover-\(pass)", $0.key, $0.value) }
        }
    }

    package var facts: [Fact] {
        switch self {
        case .isolatedStop:
            [Fact("paused", "worker stopped", 1), Fact("resumed", "running", 1)]
        case .cancelledSubscriber:
            [Fact("cancel", "exit code", 1), Fact("deliver", "executions", 1), Fact("deliver", "shared", 1)]
        case .intervening:
            [Fact("deliver", "executions", 3), Fact("deliver", "separate", 1)]
        case .parallel:
            [
                Fact("interrupt", "transactions", 2), Fact("interrupt", "first committed", 0),
                Fact("interrupt", "second committed", 1),
            ]
                + bothPasses(["exit code": 0, "pending": 0, "launches": 3, "a running": 1, "b stopped": 1])
        case .stopProof:
            [Fact("decide", "record retained", 1), Fact("decide", "undecided", 1)]
        case .badMigration: [Fact("invalid", "source intact", 1), Fact("invalid", "unpublished", 1)]
        case .migration:
            [
                Fact("exhausted", "source intact", 1), Fact("recover", "identity", 1),
                Fact("recover", "disk", 1), Fact("recover", "removed", 1), Fact("recover", "unrelated", 1),
            ]
        case .imageProtection:
            [Fact("retry", "exit code", 0), Fact("retry", "reason", 1), Fact("retry", "replacement", 1)]
        case .batchStop:
            [Fact("stop", "accepted", 1)] + bothPasses(["exit code": 0, "pending": 0])
        case .leaseOwner:
            [
                Fact("preview", "blocked", 1), Fact("status", "blocked", 1),
                Fact("recover", "retained", 1), Fact("release", "exit code", 0),
            ]
        case .transactionPreview:
            [Fact("recover", "released", 1)] + bothPasses(["pending": 1, "leases": 1, "session": 1])
        case .sessionFence:
            [
                Fact("retire", "changed", 1), Fact("late-inspect", "current", 1),
                Fact("late", "all mutations rejected", 1), Fact("late", "preserved", 1),
            ]
        case .disconnect:
            [
                Fact("recover", "launch requests", 1), Fact("recover", "manual stop", 1),
                Fact("recover", "no bindings", 1), Fact("recover", "exit code", 0),
            ]
        case .damagedIndex:
            [Fact("fault", "healthy", 1), Fact("fault", "blocked", 1), Fact("fault", "disk preserved", 1)]
        case .reset:
            [Fact("fault", "no launch", 1), Fact("fault", "blocked", 1)] + bothPasses(["recovered": 1])
        case .closing:
            [Fact("closed", "blocked", 1), Fact("closed", "leases", 1), Fact("closed", "bindings", 1)]
        case .release:
            [Fact("fault", "pending", 1), Fact("fault", "released", 1), Fact("fault", "no pending work", 1)]
        case .orphan:
            bothPasses(["recovered": 1, "transactions": 1, "binding": 1, "lease": 1])
        case .incompleteCreation:
            [
                Fact("retry stop", "pending", 1), Fact("retry stop", "stopped", 1),
                Fact("retry stop", "preview", 1), Fact("retry stop", "status", 1),
                Fact("retry stop", "recovered", 1),
            ]
        case .retiredBuilder: [Fact("shutdown", "retired replacement", 1)]
        case .shutdown:
            [
                Fact("shutdown", "admission", 0), Fact("shutdown", "timers", 0),
                Fact("advance-3600s", "bindings", 0), Fact("advance-3600s", "names", 0),
            ] + bothPasses(["exit code": 0, "pending": 0, "transactions": 0])
        case .crash:
            bothPasses(["exit code": 0, "pending": 0])
        case .topology:
            [Fact("shutdown", "remaining leases", 0), Fact("shutdown", "remaining bindings", 0)]
        case .guest:
            [
                Fact("startup", "call order", 1), Fact("retirement", "running", 0),
                Fact("retirement", "published", 0),
            ]
        case .confirmation, .allocation:
            [
                Fact("settled", "pending timers", 0), Fact("manual recovery", "exit code", 0),
                Fact("manual recovery", "launch requests", self == .allocation ? 2 : 1),
            ]
        case .restart:
            [Fact("recover", "exit code", 0), Fact("recover", "intent cleared", 1)]
        case .lostReply:
            bothPasses(["exit code": 0])
        case .independent:
            [
                Fact("a-restart-paused", "b reached target", 1),
                Fact("a-restart-resumed", "unfinished projects", 0),
                Fact("a-restart-resumed", "a exit code", 0), Fact("a-restart-resumed", "b exit code", 0),
            ]
        case .shared:
            [Fact("deliver shared failure", "executions", 1)]
                + (0...1).flatMap { index in
                    [
                        Fact("subscriber-\(index)", "exit code", 2),
                        Fact("subscriber-\(index)", "original diagnostic", 1),
                    ]
                }
        case .atomicRollback, .atomicCommit:
            [
                Fact("reopen", "decision", self == .atomicCommit ? 1 : 0),
                Fact("reopen", "remaining", self == .atomicCommit ? 1 : 0),
            ]
        case .receipt:
            [Fact("shutdown", "receipt", 1)]
        case .handoff:
            [
                Fact("exhausted", "targets", 1), Fact("exhausted", "preview", 1),
                Fact("offline", "retained", 1), Fact("offline", "rejected", 1),
                Fact("recover", "exit code", 0), Fact("recover", "cleared", 1),
            ]
        case .sibling:
            [
                Fact("quarantine", "down", 0), Fact("quarantine", "child", 0),
                Fact("quarantine", "stop", 1), Fact("quarantine", "start", 1),
                Fact("quarantine", "recover", 0), Fact("repair", "exit code", 0),
                Fact("repair", "running", 1), Fact("repair", "launches", 5),
            ]
        case .replacement:
            [Fact("interrupted", "injected", 1), Fact("interrupted", "launches", 2)]
                + bothPasses(["exit code": 0, "pending": 0])
        case .attempt:
            [Fact("writer", "reached", 1), Fact("writer", "durable budget", 1)]
                + bothPasses([
                    "exit code": 0, "budget cleared": 1, "transactions": 0, "pending": 0, "launches": 0,
                ])
        case .migrationCrash:
            [Fact("writer", "reached", 1)]
                + bothPasses([
                    "members": 1, "identity": 1, "boot": 1,
                    "reservations": 1, "legacy files": 0, "folders": 1,
                    "rootfs.ext4": 1, "stdout.log": 1, "stderr.log": 1,
                ])
        case .race:
            [Fact("interleave", "reached", 1)] + bothPasses(["exit code": 0, "pending": 0, "stable": 1])
        case .durableWrite:
            [Fact("writer", "reached", 1), Fact("read-1", "observed", 1), Fact("read-2", "observed", 1)]
        case .hostReconnect:
            [
                Fact("live", "blocked", 1), Fact("live", "running", 1), Fact("blocked", "reason", 1),
                Fact("blocked", "denied", 1), Fact("blocked", "leases", 0), Fact("available", "fixed", 1),
                Fact("available", "stale rejected", 1), Fact("available", "repeat", 0),
                Fact("available", "stable", 1),
            ]
        case .stopCrash:
            [Fact("interrupt", "reached", 1)] + bothPasses(["exit code": 0, "pending": 0, "peer stopped": 1])
        case .interruption:
            [Fact("injection", "injected", 1), Fact("recover-2", "idle", 1)]
                + bothPasses(["exit code": 0, "leases": 0, "bindings": 0, "transactions": 0, "subnets": 0])
        case .migrationWrites:
            bothPasses([
                "journal": 0, "owner": 1, "configuration": 1, "contents": 1, "addresses": 1, "source": 0,
            ])
        case .imageWrites:
            bothPasses(["journal": 0, "disk": 0, "tag": 0, "exit code": 0]) + [Fact("recover-2", "repeat", 1)]
        case .removalCrash:
            bothPasses(["exit code": 0, "pending": 0, "trash": 0, "launches": 1])
        case .diskBudget:
            [Fact("exhausted", "disk", 1), Fact("exhausted", "preview", 1)]
                + bothPasses(["exit code": 0, "disk": 0])
        case .concurrent:
            [
                Fact("first writer paused", "second committed", 1),
                Fact("both writers resumed", "pending", 0), Fact("both writers resumed", "launches", 3),
                Fact("both writers resumed", "attached", 1),
            ]
        case .interrupted:
            [Fact("interrupted", "operations", 2)]
                + bothPasses([
                    "exit code": 0, "operations": 0, "transactions": 0, "launches": 2, "worker identity": 1,
                ])
        }
    }

    package var rule: String {
        let required = facts.map { "\($0.step).\($0.name)=\($0.value)" }.sorted()
        return "contract/\(rawValue) -> " + required.joined(separator: ", ")
    }
}
