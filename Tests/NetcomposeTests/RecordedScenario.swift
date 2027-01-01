import Domain
import Foundation
import TestModel
import Testing

enum RecordedScenario: Codable, Equatable, Sendable {
    case attempt(AutomaticAttempt)
    case migrationCrash(MigrationCrash)
    case race(Interleaving)
    case durableWrite(DurableWrite)
    case replacement(NetworkReplacement)
    case stopCrash(StopCrash)
    case shutdown(ShutdownScenario)
    case interruption(NetworkInterruption)
    case crash(CrashScenario)
    case topology(TopologyScenario)
    case guest(GuestScenario)
    case boundary(RecoveryBoundary)
    case incident(Incident)
    case obligation(ObligationScenario)
    case storage(StorageScenario)
    case confirmation(Int)
    case allocation(Int)
    case interruptedRestart(RestartPolicy, sent: Bool)
    case lostReply(RestartPolicy)
    case independent(Action)
    case shared(Action)
    case atomicity(AtomicBoundary)

    var id: String {
        switch self {
        case .interruption(let input): "interruption-\(input.id)"
        case .attempt(let input): "attempt-\(input.id)"
        case .migrationCrash(let input): "migrationCrash-\(input.id)"
        case .race(let input): "race-\(input.id)"
        case .durableWrite(let input): "durableWrite-\(input.id)"
        case .replacement(let input): "replacement-\(input.id)"
        case .stopCrash(let input): "stopCrash-\(input.id)"
        case .shutdown(let input): "shutdown-\(input.boundary)-\(input.pause)-\(input.loseReply)"
        case .crash(let input): "crash-\(input.id)"
        case .topology(let input): "topology-\(input.id)"
        case .guest(let input): "guest-\(input.id)"
        case .boundary(let input): "boundary-\(input.id)"
        case .obligation(let input): "obligation-\(input.rawValue)"
        case .incident(let input): "incident-\(input.rawValue)"
        case .storage(let input): "storage-\(input.id)"
        case .confirmation(let attempt): "confirmation-\(attempt)"
        case .allocation(let attempt): "allocation-\(attempt)"
        case .interruptedRestart(let policy, let sent): "restart-\(policy.text)-\(sent)"
        case .lostReply(let policy): "lost-reply-\(policy.text)"
        case .independent(let action): "independent-\(action.rawValue)"
        case .shared(let action): "shared-\(action.rawValue)"
        case .atomicity(let boundary): "atomicity-\(boundary.rawValue)"
        }
    }

    var rule: String {
        switch self {
        case .interruption(let input): input.rule
        case .attempt(let input): input.rule
        case .migrationCrash(let input): input.rule
        case .race(let input): input.rule
        case .durableWrite(let input): input.rule
        case .replacement(let input): input.rule
        case .stopCrash(let input): input.rule
        case .shutdown(let input): input.rule
        case .crash(let input): Evidence.crash(input)
        case .topology(let input): input.rule
        case .guest(let input): input.rule
        case .storage(let input): input.rule
        case .boundary(let input): input.rule
        case .obligation(let input): input.rule
        case .incident(let input): "regression/\(input.rawValue)"
        case .confirmation(let attempt): Evidence.confirmation(attempt)
        case .allocation(let attempt): Evidence.allocation(attempt)
        case .interruptedRestart(let policy, let sent): Evidence.policy(policy, sent: sent)
        case .lostReply(let policy): Evidence.policy(policy, sent: nil)
        case .independent(let action): Evidence.concurrent(action)
        case .shared(let action): Evidence.shared(action)
        case .atomicity(let boundary): Evidence.atomicity(boundary)
        }
    }

    private var contract: ObservationContract? {
        switch self {
        case .obligation: nil
        case .incident(let input): input.contract
        case .storage(let input): input.first.point.migration ? .migrationWrites : .imageWrites
        case .interruption: .interruption
        case .attempt: .attempt
        case .migrationCrash: .migrationCrash
        case .race: .race
        case .durableWrite: .durableWrite
        case .replacement: .hostReconnect
        case .stopCrash: .stopCrash
        case .shutdown: .shutdown
        case .crash: .crash
        case .topology: .topology
        case .guest: .guest
        case .confirmation: .confirmation
        case .allocation: .allocation
        case .interruptedRestart: .restart
        case .lostReply: .lostReply
        case .independent: .independent
        case .shared: .shared
        case .atomicity(let cut): cut == .afterCommit ? .atomicCommit : .atomicRollback
        case .boundary(let input):
            switch input {
            case .receipt: .receipt
            case .handoff: .handoff
            case .sibling: .sibling
            case .diskBudget: .diskBudget
            case .replacement: .replacement
            case .removalCrash: .removalCrash
            case .concurrent: .concurrent
            case .interrupted: .interrupted
            }
        }
    }

    func run(trial: Evidence.Trial? = nil) async throws -> RecordedTrace {
        let fixture = RecoveryContractTests()
        var trace = RecordedTrace(input: self)
        do {
            switch self {
            case .interruption(let input): try await fixture.runInterruption(input, trace: &trace)
            case .attempt(let input): try await fixture.runAttempt(input, trace: &trace)
            case .migrationCrash(let input): try await fixture.runMigrationCrash(input, trace: &trace)
            case .race(let input): try await fixture.runRace(input, trace: &trace)
            case .durableWrite(let input): try await fixture.runDurableWrite(input, trace: &trace)
            case .replacement(let input): try await fixture.runReplacement(input, trace: &trace)
            case .stopCrash(let input): try await fixture.runStopCrash(input, trace: &trace)
            case .shutdown(let input): try await fixture.runShutdown(input, trace: &trace)
            case .crash(let input): try await fixture.runCrash(input, trace: &trace)
            case .topology(let input): try await fixture.runTopology(input, trace: &trace)
            case .guest(let input): try await fixture.runGuest(input, trace: &trace)
            case .boundary(let input): try await fixture.runBoundary(input, trace: &trace)
            case .obligation(let input):
                try await LifecycleRegressionTests().runObligation(input, trace: &trace)
            case .incident(let input): try await fixture.runIncident(input, trace: &trace)
            case .storage(let input):
                if input.first.point.migration {
                    try fixture.runMigrationWrites(input, trace: &trace)
                } else {
                    try await ImageRemovalTests().runImageWrites(input, trace: &trace)
                }
            case .confirmation(let attempt): try await fixture.runConfirmation(attempt, trace: &trace)
            case .allocation(let attempt): try await fixture.runAllocation(attempt, trace: &trace)
            case .interruptedRestart(let policy, let sent):
                try await fixture.runRestart(policy, sent: sent, trace: &trace)
            case .lostReply(let policy): try await fixture.runLostReply(policy, trace: &trace)
            case .independent(let action): try await fixture.runIndependent(action, trace: &trace)
            case .shared(let action): try await fixture.runShared(action, trace: &trace)
            case .atomicity(let boundary):
                try await DatabaseCrashTests().runAtomicity(boundary, trace: &trace)
            }
        } catch {
            if !trace.checks.isEmpty {
                try trial?.finish(trace.violation == nil ? .unchecked : trace.outcome)
            }
            trace.check("completed", expected: true, actual: false)
            try ScenarioResult.recorded(trace).save("incomplete")
            throw error
        }
        return trace
    }

    var rules: [String] {
        if case .incident(let incident) = self { return incident.rules }
        if case .obligation(let scenario) = self { return [rule] + scenario.invariantRules }
        return [rule]
    }

    var requiredFacts: [ObservationContract.Fact] {
        if case .obligation(let scenario) = self { return scenario.facts }
        return contract?.facts ?? []
    }

    func verify() async throws {
        let trial = try Evidence.Trial(rules + [contract?.rule].compactMap { $0 })
        let trace = try await run(trial: trial)
        if let failure = trace.failure {
            try trial.finish(trace.outcome)
            try ScenarioResult.recorded(trace).save("original")
            Issue.record("\(failure)")
        } else {
            try trial.finish(.passed)
        }
    }
}

/// Checkpoints accept only logical names and scalar facts. No runtime output,
/// host path, environment payload or storage content enters a recording.
struct RecordedTrace: Codable, Sendable {
    struct Check: Equatable, Codable, Sendable {
        let step: String
        let fact: String
        let expected: Int
        let actual: Int

        var observation: String { "\(step).\(fact)=\(actual)" }
    }

    let input: RecordedScenario
    private(set) var step = "setup"
    private(set) var checks = [Check]()

    mutating func mark(_ step: String) { self.step = step }

    mutating func check(_ fact: String, expected: Int, actual: Int) {
        checks.append(Check(step: step, fact: fact, expected: expected, actual: actual))
    }

    mutating func check(_ fact: String, expected: Bool, actual: Bool) {
        check(fact, expected: expected ? 1 : 0, actual: actual ? 1 : 0)
    }

    private var missing: ObservationContract.Fact? {
        var required = input.requiredFacts
        if case .durableWrite(let write) = input {
            for pass in 1...2 {
                for (name, value) in write.expected.sorted(by: { $0.key < $1.key }) {
                    required.append(.init("read-\(pass)", name, value))
                }
            }
        }
        if case .interruption(let input) = input {
            required.append(.init("injection", "fault count", input.cuts.count))
        }
        if case .migrationCrash(let scenario) = input, scenario.retry != nil {
            required.append(.init("retry", "injected", 1))
        }
        if case .storage(let scenario) = input {
            for (offset, _) in scenario.faults.enumerated() {
                required.append(.init("interrupt-\(offset + 1)", "injected", 1))
            }
        }
        if case .topology(let scenario) = input {
            for (offset, event) in scenario.steps.enumerated() {
                let phase = "\(offset)-\(event.label)"
                required += [
                    .init(phase, "lease identities", 1), .init(phase, "transactions", 0),
                    .init(phase, "pending", 0),
                ]
                if event.command == .retryDetach || event.command == .retryLostReply {
                    required.append(.init(phase, "injected", 1))
                    required.append(.init(phase, "recovery pending", 1))
                }
            }
        }
        return required.first { fact in
            !checks.contains { $0.step == fact.step && $0.fact == fact.name && $0.expected == fact.value }
        }
    }

    var violation: Check? { checks.first { $0.expected != $0.actual } }

    func reproduces(_ original: Self) -> Bool {
        guard let now = violation, let prior = original.violation else { return false }
        guard case .topology(let next) = input, case .topology(let old) = original.input else {
            return input == original.input && now == prior
        }
        let step = now.step.split(separator: "-", maxSplits: 1).last
        let originalStep = prior.step.split(separator: "-", maxSplits: 1).last
        return next.layout == old.layout && step == originalStep && now.fact == prior.fact
            && now.expected == prior.expected && now.actual == prior.actual
            && next.steps.filter { $0.command == .loseDetach || $0.command.recovery }
                == old.steps.filter { $0.command == .loseDetach || $0.command.recovery }
    }

    var outcome: VerificationReport.Outcome {
        if let violation {
            let witness = ["injected", "reached", "fault count"].contains(violation.fact)
            return witness && violation.actual < violation.expected ? .unreached : .failed
        }
        return missing == nil ? .passed : .unchecked
    }

    var failure: String? {
        guard let index = checks.firstIndex(where: { $0.actual != $0.expected }) else {
            guard let missing else { return nil }
            return "\(input.id) / missing check \(missing.step).\(missing.name) expected \(missing.value)"
        }
        let issue = checks[index]
        let before = checks.prefix(index).suffix(3).map(\.observation)
        let final = checks.suffix(3).map(\.observation)
        return """
            \(input.id) / \(issue.step) / \(issue.fact) expected \(issue.expected), observed \(issue.actual)
            previous \(before.isEmpty ? "setup" : before.joined(separator: ", "))
            final \(final.joined(separator: ", "))
            """
    }
}
