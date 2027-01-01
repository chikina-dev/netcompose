package struct CommitTrace: Codable, Sendable {
    package enum Violation: String, Codable, Error {
        case wrongFault, wrongOrder, unexpectedLaunch, incompleteCleanup, wrongStopIntent
        case wrongTimer, wrongPublication, wrongAttachment
    }

    package struct Observation: Codable, Equatable, Sendable {
        package let step: CommitScenario.Step
        package let launches: Int
        package let pending: Bool
        package let applied: Bool
        package let attached: Bool
        package let stopped: Bool
        package let retryArmed: Bool?
        package let published: Bool?

        var facts: String {
            let timer = retryArmed.map(String.init) ?? "unknown"
            let running = published.map(String.init) ?? "unknown"
            return "launches=\(launches) pending=\(pending) applied=\(applied) attached=\(attached) "
                + "stopped=\(stopped) timer=\(timer) published=\(running)"
        }
    }

    package let scenario: CommitScenario
    package private(set) var history = [Observation]()
    package private(set) var firstViolation: Violation?
    package private(set) var firstFailureIndex: Int?

    package init(_ scenario: CommitScenario) { self.scenario = scenario }

    package mutating func observe(
        _ step: CommitScenario.Step,
        launches: Int,
        pending: Bool,
        applied: Bool,
        attached: Bool,
        stopped: Bool,
        retryArmed: Bool,
        published: Bool
    ) {
        let sample = Observation(
            step: step,
            launches: launches,
            pending: pending,
            applied: applied,
            attached: attached,
            stopped: stopped,
            retryArmed: retryArmed,
            published: published
        )
        history.append(sample)
        if firstViolation == nil, let issue = violation(sample) {
            firstViolation = issue
            firstFailureIndex = history.count - 1
        }
    }

    private func expectation(at index: Int) -> Observation {
        let steps = history.prefix(index + 1).map(\.step)
        let confirmed = steps.contains(.confirm)
        let stopped = scenario.shouldStop(after: steps)
        let exited = steps.contains(.exitGuest)
        let launches = scenario.expectedLaunches(after: steps)
        let active = !stopped && (!exited || launches == 2)

        return Observation(
            step: history[index].step,
            launches: launches,
            pending: !confirmed,
            applied: confirmed || scenario.fault == .lostReply,
            attached: active,
            stopped: stopped,
            retryArmed: exited && !steps.contains(.deliverDeadline) && !stopped,
            published: confirmed && active
        )
    }

    private func violation(_ observed: Observation) -> Violation? {
        guard scenario.steps.starts(with: history.map(\.step)) else { return .wrongOrder }
        let expected = expectation(at: history.count - 1)
        let wrongCommit = observed.pending != expected.pending || observed.applied != expected.applied
        if expected.pending && wrongCommit { return .wrongFault }
        if observed.launches != expected.launches { return .unexpectedLaunch }
        if wrongCommit { return .incompleteCleanup }
        if observed.stopped != expected.stopped { return .wrongStopIntent }
        if observed.attached != expected.attached { return .wrongAttachment }
        if let armed = observed.retryArmed, armed != expected.retryArmed { return .wrongTimer }
        if let published = observed.published, published != expected.published { return .wrongPublication }
        return nil
    }

    package func reproduces(_ original: Self) -> Bool {
        guard let index = firstFailureIndex, let first = original.firstFailureIndex,
            history.indices.contains(index), original.history.indices.contains(first)
        else { return false }
        return firstViolation == original.firstViolation
            && scenario.fault == original.scenario.fault
            && scenario.order == original.scenario.order
            && scenario.foreground == original.scenario.foreground
            && scenario.exit == original.scenario.exit
            && expectation(at: index) == original.expectation(at: first)
            && history[index] == original.history[first]
    }

    package var complete: Bool {
        firstViolation == nil && history.map(\.step) == scenario.steps
    }

    package var summary: String {
        guard let index = firstFailureIndex, history.indices.contains(index), let issue = firstViolation
        else {
            return complete ? "passed" : "incomplete trace"
        }
        let observed = history[index]
        let steps = history.prefix(index + 1).map(\.step)
        let expected = expectation(at: index)
        return """
            app / \(issue.rawValue) at \(steps.map(\.rawValue).joined(separator: " → "))
            expected \(expected.facts)
            observed \(observed.facts)
            final \(history.last?.facts ?? "unobserved")
            """
    }
}


package struct Coverage {
    package let missing: Set<CommitScenario>
    package let violations: [CommitTrace]
    package var passed: Bool { missing.isEmpty && violations.isEmpty }

    package init(required: [CommitScenario], attempts: [CommitTrace]) {
        missing = Set(required).subtracting(attempts.filter(\.complete).map(\.scenario))
        violations = attempts.filter { $0.firstViolation != nil }
    }
}
