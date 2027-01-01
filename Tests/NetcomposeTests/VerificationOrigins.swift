import Domain
import Foundation
import TestModel

/// Keep the way a premise was established separate from the assertion it proves.
enum VerificationOrigin: String, CaseIterable {
    case constructed, executed, compiler, mutation, contract

    static func classify(_ rule: String) throws -> Self {
        let components = rule.split(separator: "/", maxSplits: 2)
        guard components.count >= 2 else { throw Problem("Invalid verification rule") }
        switch components[0] {
        case "node":
            guard
                [
                    "storage.logs", "storage.removal", "storage.creation", "storage.purge", "runtime.vm",
                    "network.session", "network.attachment", "restart.history", "activation.launch",
                    "controller.stop", "project.name", "daemon.admission",
                ]
                .contains(
                    components[1]
                ), components.count == 3
            else {
                break
            }
            switch components[2].split(separator: "/").first {
            case "state", "input", "transition", "effect": return .constructed
            case "contract": return .contract
            case "recovery": return .executed
            default: break
            }
        case "compiler": return .compiler
        case "mutation": return .mutation
        case "contract", "structure": return .contract
        case "storage", "atomicity", "action", "transition", "pair", "crash": return .constructed
        case "model", "interruption", "shutdown", "commit", "joint", "network", "recovery", "topology",
            "timer", "sharing", "admission", "guest":
            return .executed
        case "policy": return components[1] == "lostReply" ? .executed : .constructed
        case "attempt": return .constructed
        case "migrationCrash": return .constructed
        case "race": return .executed
        case "durableWrite": return .constructed
        case "replacement": return .executed
        case "stopCrash": return .executed
        case "boundary":
            if components[1] == "constructed" { return .constructed }
            if components[1] == "executed" { return .executed }
        case "regression":
            if components[1] == "incompleteCreation" { return .executed }
            if let example = Incident(rawValue: String(components[1])) {
                switch example {
                case .coldParallel, .warmParallel, .missingStopEvidence, .previewTransaction,
                    .remoteOnlyLease, .invalidMigration, .migrationResume, .replacementImage, .changedOwner:
                    return .constructed
                case .invalidIndex, .damagedConfig, .builderRetirement, .builderCleanupFailure, .resetFence,
                    .shutdownFence,
                    .exitFirst, .disconnectFirst, .interruptedStop, .completedStop, .stopDuringUnrelatedUp,
                    .subscriberCancellation, .interveningMutation, .orphanBinding, .resetBeforeRestore,
                    .shutdownDuringRecovery, .subnetRelease, .unpublishedLogs:
                    return .executed
                }
            }
        default: break
        }
        throw Problem("Missing origin for \(rule)")
    }

    static func write(_ rules: [String], in root: URL) throws {
        let groups = try Dictionary(grouping: rules, by: classify)
        let directory = root.appendingPathComponent("origins")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for origin in allCases {
            let items = groups[origin, default: []]
            print("Required \(origin.rawValue): \(items.count)")
            try (items.joined(separator: "\n") + "\n").write(
                to: directory.appendingPathComponent(origin.rawValue + ".txt"),
                atomically: true,
                encoding: .utf8
            )
        }
    }
}
