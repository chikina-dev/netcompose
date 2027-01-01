import Domain
import Foundation
import TestModel
import TestSupport
import Testing

@Test func missingOrInvalidEvidenceCannotBeRepairedByRepeatingAnotherCase() throws {
    let required = CommitScenario.required
    let scenario = try #require(
        required.first {
            $0.foreground && $0.fault == .undelivered && $0.order == .deadlineFirst
        }
    )
    func trial(
        prefix: Int = 4,
        launchesAtDeadline: Int = 1,
        skipFault: Bool = false
    ) -> CommitTrace {
        var trace = CommitTrace(scenario)
        for (offset, step) in scenario.steps.prefix(prefix).enumerated() {
            trace.observe(
                step,
                launches: offset == 2 ? launchesAtDeadline : 1,
                pending: offset < 3,
                applied: skipFault || offset == 3,
                attached: offset == 0,
                stopped: offset == 3,
                retryArmed: offset == 1,
                published: false
            )
        }
        return trace
    }

    let success = trial()
    let failed = trial(launchesAtDeadline: 2)
    #expect(success.complete)
    #expect(failed.firstViolation == .unexpectedLaunch)
    #expect(trial(skipFault: true).firstViolation == .wrongFault)
    let replay = try JSONDecoder().decode(CommitTrace.self, from: JSONEncoder().encode(failed))
    #expect(replay.reproduces(failed))
    #expect(!trial(launchesAtDeadline: 3).reproduces(failed))
    #expect(failed.summary.contains("expected launches=1"))
    #expect(failed.summary.contains("observed launches=2"))
    #expect(failed.summary.contains("final launches=1"))
    #expect(!trial(skipFault: true).reproduces(failed))
    #expect(!trial(prefix: 2).reproduces(failed))
    #expect(!Coverage(required: required, attempts: Array(repeating: success, count: required.count)).passed)
    #expect(!Coverage(required: [scenario], attempts: [trial(prefix: 3), trial(skipFault: true)]).passed)
    #expect(!Coverage(required: [scenario], attempts: [failed, success]).passed)
    #expect(Coverage(required: [scenario], attempts: [success]).passed)
}


@Test func repeatedEvidenceCannotReplaceAMissingOrWeakenedObservation() {
    var trace = RecordedTrace(input: .atomicity(.afterCommit))
    trace.mark("reopen")
    trace.check("decision", expected: 1, actual: 1)
    trace.check("decision", expected: 1, actual: 1)
    trace.check("remaining", expected: 0, actual: 0)
    #expect(trace.failure?.contains("missing check reopen.remaining expected 1") == true)
    #expect(Set(ObservationContract.allCases.map(\.rule)).count == ObservationContract.allCases.count)
    #expect(ObservationContract.allCases.allSatisfy { !$0.facts.isEmpty })
    #expect(throws: Problem.self) { try VerificationOrigin.classify("unclassified/effect") }
    let empty = RecoveryTrace(.lostProcessStart)
    #expect(empty.diagnostic?.contains("missing recovery observations") == true)
}

@Test func retryAndRepairShareOneReleaseObligation() throws {
    let scenario = try #require(
        RecoveryScenario.repeatedStops.first {
            $0.primary.effect == .stopConfirmed && $0.primary.timing == .before
        }
    )

    func observe(_ releases: [RecoveryTrace.Stage]) -> String? {
        var trace = RecoveryTrace(scenario)
        _ = trace.record(.stopConfirmed, .before, during: .primary)
        for stage in releases {
            _ = trace.record(.release, .before, during: stage)
            _ = trace.record(.release, .after, during: stage)
        }
        for effect in [RecoveryScenario.Effect.inspect, .restore, .inspect] {
            _ = trace.record(effect, .before, during: .repair)
            _ = trace.record(effect, .after, during: .repair)
        }
        trace.verify(
            .init(
                outcome: .stopped,
                diskPresent: true,
                ownsLease: false,
                attached: false,
                pending: false,
                launches: 1
            )
        )
        return trace.violation
    }

    #expect(observe([.retryStop]) == nil)
    #expect(observe([.repair]) == nil)
    #expect(observe([]) == "release coverage expected 1, observed 0")
    #expect(observe([.probe]) == "release coverage expected 1, observed 0")
    #expect(observe([.retryStop, .repair]) == "release coverage expected 1, observed 2")
}


@Test func reductionPreservesFaultAndFirstViolationBoundary() throws {
    let input = try #require(
        (0..<128).lazy.map { RecoveryScenario.generate(seed: UInt64($0)) }
            .first { !$0.shorterCandidates().isEmpty }
    )
    let candidate = try #require(input.shorterCandidates().first)
    func run(_ scenario: RecoveryScenario, stage: RecoveryTrace.Stage) -> RecoveryTrace {
        var trace = RecoveryTrace(scenario)
        _ = trace.record(scenario.primary.effect, scenario.primary.timing, during: .primary)
        _ = trace.record(.launch, .after, during: .primary)
        _ = trace.record(.launch, .before, during: stage)
        trace.fail("later failure")
        return trace
    }
    let original = run(input, stage: .repair)
    let data = try JSONEncoder().encode(original)
    let restored = try JSONDecoder().decode(RecoveryTrace.self, from: data)
    #expect(restored.scenario == input)
    #expect(restored.violation == "launch before previous VM stopped")
    #expect(run(candidate, stage: .repair).reproduces(restored))
    #expect(!run(candidate, stage: .repeatRepair).reproduces(restored))
}


/// A new modeled operation or effect must have an executable witness. Also
/// verify that the recovery matrix covers every reachable occurrence, not just
/// the first call to a repeated operation.
@Test func everyEffectHasBothFaultTimings() throws {
    let recovery = RecoveryScenario.required + NetworkFailure.required.map(RecoveryScenario.init)
    let timings = Set(RecoveryScenario.Timing.allCases)
    let base = recovery.filter { $0.secondary == nil }
    try #require(Set(base.map(\.operation)) == Set(RecoveryScenario.Operation.allCases))
    let faults = recovery.flatMap { [$0.primary, $0.secondary].compactMap { $0 } }
    for effect in RecoveryScenario.Effect.allCases {
        let covered = Set(faults.filter { $0.effect == effect }.map(\.timing))
        #expect(covered == timings, "Missing fault boundary for \(effect)")
    }
    for scenario in base {
        let variants = recovery.filter {
            $0.operation == scenario.operation && $0.primary == scenario.primary
        }
        let injected = variants.compactMap(\.secondary)
        var counts = [RecoveryScenario.Effect: Int]()
        for point in scenario.faultSites.sites.map(\.effect) {
            counts[point, default: 0] += 1
            let ordinal = counts[point, default: 0]
            let witnesses = injected.filter { $0.effect == point && $0.ordinal == ordinal }
            #expect(Set(witnesses.map(\.timing)) == timings, "\(scenario.id), \(point) #\(ordinal)")
        }
        #expect(injected.count == scenario.faultSites.sites.count * timings.count)
    }

    let commands = NetworkInterruption.required.flatMap(\.cuts)
    for point in NetworkInterruption.Point.allCases {
        #expect(Set(commands.filter { $0.point == point }.map(\.timing)) == timings)
    }
    let storage = StorageScenario.required.flatMap(\.faults)
    for point in StorageScenario.Point.allCases {
        #expect(Set(storage.filter { $0.point == point }.map(\.timing)) == timings)
    }
    let guest = GuestScenario.required.flatMap { [$0.startup, $0.cleanup].compactMap { $0 } }
    for action in GuestScenario.Action.allCases {
        #expect(Set(guest.filter { $0.action == action }.map(\.timing)) == timings)
    }
}


@Test func aPassingRetryCannotReplaceAnUnfinishedOrFailedAttempt() {
    let required: Set<String> = ["missing", "no fault", "no check", "mismatch", "pass"]
    let attempts: [VerificationReport.Attempt] = [
        .init(["pass", "extra", "mismatch"], .passed),
        .init(["mismatch"], .failed), .init(["no fault"], .unreached), .init(["no check"], .unchecked),
        .init(["mismatch", "no fault", "no check"], .passed),
    ]
    let report = VerificationReport(required: required, attempts: attempts)
    #expect(!report.passed)
    #expect(
        report.results == [
            "missing": .notGenerated, "no fault": .unreached, "no check": .unchecked,
            "mismatch": .failed, "pass": .passed, "extra": .unexpected,
        ]
    )
    #expect(VerificationReport(required: required, attempts: attempts.reversed()).results == report.results)
}


extension Evidence {
    struct Trial {
        private let file: URL?
        private let rules: [String]

        init(_ rules: [String]) throws {
            self.rules = rules
            guard let path = ProcessInfo.processInfo.environment["NETCOMPOSE_EVIDENCE"] else {
                file = nil
                return
            }
            let directory = URL(fileURLWithPath: path).appendingPathComponent("attempts")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            file = directory.appendingPathComponent(UUID().uuidString + ".json")
            try finish(.unreached)
        }

        func finish(_ outcome: VerificationReport.Outcome) throws {
            guard let file else { return }
            let attempt = VerificationReport.Attempt(rules, outcome)
            try JSONEncoder().encode(attempt).write(to: file, options: .atomic)
        }
    }

}


@Test func recordVerificationScope() throws {
    guard let directory = ProcessInfo.processInfo.environment["NETCOMPOSE_EVIDENCE"] else { return }
    let root = URL(fileURLWithPath: directory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var rules = verificationScope()
    if let path = ProcessInfo.processInfo.environment["NETCOMPOSE_MODELS"] {
        rules += try FormalScope.rules(in: URL(fileURLWithPath: path))
        rules.sort()

    }
    try #require(Set(rules).count == rules.count)
    try VerificationOrigin.write(rules, in: root)
    try (rules.joined(separator: "\n") + "\n").write(
        to: root.appendingPathComponent("requirements.txt"),
        atomically: true,
        encoding: .utf8
    )
}


@Test func newNodeEvidenceCannotHideUnclassifiedOrMissingResults() {
    let required = Set(["node/example/state/one", "node/example/state/two", "node/example/input/one"])
    let report = VerificationReport(
        required: required,
        attempts: [
            .init(["node/example/state/one"], .unclassified),
            .init(["node/example/state/one", "node/example/state/two", "node/example/state/extra"], .passed),
        ]
    )
    #expect(!report.passed)
    #expect(report.results["node/example/state/one"] == .unclassified)
    #expect(report.results["node/example/input/one"] == .notGenerated)
    #expect(report.results["node/example/state/extra"] == .unexpected)
    #expect(report.nodeSummary == ["node/example/input 0/1", "node/example/state 1/2"])
}


extension NodeContract {
    static func verifyExploration(
        from initial: [State],
        decision: (State, Input) -> Decision,
        verify: (Graph.Step) throws -> State
    ) throws {
        let trial = try Evidence.Trial(explorationRules)
        let graph: Graph.Result
        do {
            graph = try Graph.run(
                from: initial,
                outcomes: { state, input in
                    if case .write = decision(state, input) { return Array(Delivery.allCases) }
                    return [.success]
                },
                verify: verify
            )
        } catch let error as ExplorationFailure {
            switch error {
            case .unclassified: try trial.finish(.unclassified)
            case .unreached: try trial.finish(.unreached)
            case .violation: try trial.finish(.failed)
            }
            throw error
        }

        let covered = observed(in: graph, decision: decision)
        let required = Set(explorationRules)
        try trial.finish(covered == required ? .passed : .unchecked)
        try #require(covered == required)
    }
}
