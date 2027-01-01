package struct RecoveryTrace: Codable, Sendable {
    package enum Stage: String, Codable, Sendable {
        case setup, primary, secondary, retryStop, repair, repeatRepair, probe
    }
    package struct Event: Codable, Equatable, Sendable {
        package let stage: Stage
        package let effect: RecoveryScenario.Effect
        package let timing: RecoveryScenario.Timing
        package let interrupted: Bool
    }

    package struct Observation: Codable, Equatable, Sendable {
        package let outcome: RecoveryScenario.Outcome
        package let diskPresent: Bool
        package let ownsLease: Bool
        package let attached: Bool
        package let pending: Bool
        package let launches: Int

        package init(
            outcome: RecoveryScenario.Outcome,
            diskPresent: Bool,
            ownsLease: Bool,
            attached: Bool,
            pending: Bool,
            launches: Int
        ) {
            self.outcome = outcome
            self.diskPresent = diskPresent
            self.ownsLease = ownsLease
            self.attached = attached
            self.pending = pending
            self.launches = launches
        }
    }

    package let scenario: RecoveryScenario
    package private(set) var events = [Event]()
    package private(set) var results = [Observation]()
    package private(set) var violation: String?
    package private(set) var firstViolationAt: Event?
    private var liveGuest = false

    package init(_ scenario: RecoveryScenario) { self.scenario = scenario }

    package mutating func record(
        _ effect: RecoveryScenario.Effect,
        _ timing: RecoveryScenario.Timing,
        during observedStage: Stage
    ) -> Bool {
        let inlineRelease = scenario.releasesDuringRestart && effect == .release && observedStage == .primary
        let stage: Stage = inlineRelease ? .secondary : observedStage
        let fault = stage == .primary ? scenario.primary : (stage == .secondary ? scenario.secondary : nil)
        let lostObservation =
            stage == .primary && fault?.effect == .commit && effect == .inspect
            && events.contains { $0.stage == .primary && $0.effect == .commit && $0.interrupted }
        let ordinal =
            1
            + events.filter {
                $0.stage == stage && $0.effect == effect && $0.timing == timing
            }.count
        let inject =
            fault?.timing == timing
            && (lostObservation || (fault?.effect == effect && ordinal == fault?.ordinal))
        events.append(Event(stage: stage, effect: effect, timing: timing, interrupted: inject))
        if effect == .launch && timing == .before && liveGuest { fail("launch before previous VM stopped") }
        if effect == .launch && timing == .after { liveGuest = true }
        if effect == .stop && timing == .after { liveGuest = false }
        if effect == .release && timing == .before && liveGuest { fail("release before VM stopped") }
        if effect == .abort && scenario.expectsCommit { fail("abort after commit") }
        return inject
    }

    package mutating func fail(_ reason: String) {
        guard violation == nil else { return }
        violation = reason
        firstViolationAt = events.last
    }

    package mutating func verifyFaults() {
        let primary = events.filter { $0.stage == .primary && $0.interrupted }
        if scenario.primary.effect == .commit {
            if primary.map(\.effect) != [.commit, .inspect] {
                fail("Lost commit requires read-only confirmation")
            }
        } else if primary.count != 1 {
            fail("unexpected primary fault count \(primary.count)")
        }
        if scenario.secondary != nil && !events.contains(where: { $0.stage == .secondary && $0.interrupted })
        {
            fail("recovery fault not reached")
        }
    }

    package mutating func verify(_ value: Observation) {
        if scenario.secondary == nil && results.isEmpty { verifyFaultSites() }
        let expected = scenario.outcome
        if value.outcome != expected { fail("expected \(expected), observed \(value.outcome)") }
        if value.diskPresent != (expected != .absent) { fail("unexpected disk ownership") }
        if value.ownsLease != (expected == .running) { fail("unexpected lease") }
        if value.attached != (expected == .running) { fail("unexpected attachment") }
        if value.pending { fail("unfinished work") }
        switch scenario.operation {
        case .up:
            let early: [RecoveryScenario.Effect] = [.admission, .registerDisk, .unpack, .prepare]
            let started = early.contains(scenario.primary.effect) ? 0 : 1
            if value.launches != started { fail("unexpected VM launch count") }
        case .start, .restart:
            let untouched: [RecoveryScenario.Effect] = [.inspect, .admission, .restartIntent]
            let expected = untouched.contains(scenario.primary.effect) ? 1 : 2
            if value.launches != expected {
                fail("expected \(expected) launch requests, got \(value.launches)")
            }
        default:
            if value.launches != 1 { fail("unexpected VM launch count") }
        }
        if let prior = results.first, prior != value { fail("non-idempotent recovery") }
        if events.contains(where: {
            $0.stage == .repeatRepair
                && [.launch, .stop, .detach, .release, .commit, .abort].contains($0.effect)
        }) {
            fail("repeated side effect")
        }
        results.append(value)
    }

    /// Check the independently declared denominator against the real boundary.
    /// A newly introduced call must also have a reachable failure case.
    private mutating func verifyFaultSites() {
        let stage: Stage = scenario.operation == .shutdown ? .secondary : .repair
        let observed = events.filter { event in
            let inlineRelease =
                scenario.releasesDuringRestart && event.stage == .secondary && event.effect == .release
            // A second stop can complete pending work before reconciliation.
            let retry = event.stage == .retryStop && scenario.steps.contains(.repeatStop)
            return (event.stage == stage || retry || inlineRelease) && event.timing == .before
        }.map(\.effect)
        let sites = scenario.faultSites
        for effect in RecoveryScenario.Effect.allCases where effect.observableInNormalRun {
            let expected = effect == .reset && scenario.operation != .shutdown ? 0 : sites[effect]
            let actual = observed.count { $0 == effect }
            if expected != actual { fail("\(effect) coverage expected \(expected), observed \(actual)") }
        }

        if scenario.operation == .stop && scenario.steps.contains(.repeatStop) {
            let releases = events.count { $0.effect == .release && $0.timing == .after && $0.stage != .setup }
            if releases != 1 { fail("expected one completed release, observed \(releases)") }
        }
    }

    package func reproduces(_ other: Self) -> Bool {
        guard let violation, violation == other.violation, scenario.id == other.scenario.id,
            firstViolationAt == other.firstViolationAt
        else {
            return false
        }
        return events.filter(\.interrupted) == other.events.filter(\.interrupted)
    }

    package var outcome: VerificationReport.Outcome {
        let primary = events.contains { $0.stage == .primary && $0.interrupted }
        let secondary = events.contains { $0.stage == .secondary && $0.interrupted }
        if !primary || (scenario.secondary != nil && !secondary) { return .unreached }
        if violation != nil { return .failed }
        return results.count == 2 ? .passed : .unchecked
    }

    package var diagnostic: String? {
        guard let violation else {
            guard results.count == 2 else { return "\(scenario.id) / missing recovery observations" }
            if outcome == .unreached { return "\(scenario.id) / planned fault not reached" }
            return nil
        }
        let at = firstViolationAt.map { "\($0.stage) \($0.effect) \($0.timing)" } ?? "setup"
        let faults = events.filter(\.interrupted).map { "\($0.stage) \($0.effect) \($0.timing)" }
        let checkpoints = results.enumerated().map { index, value in
            "recovery \(index + 1) observed \(value.outcome) launches=\(value.launches) "
                + "disk=\(value.diskPresent) lease=\(value.ownsLease) "
                + "attached=\(value.attached) pending=\(value.pending)"
        }
        return
            ([
                "\(scenario.id) / \(at) / \(violation)",
                "faults \(faults.joined(separator: " → "))",
                "expected \(scenario.outcome), no pending operations",
            ] + checkpoints).joined(separator: "\n")
    }
}
