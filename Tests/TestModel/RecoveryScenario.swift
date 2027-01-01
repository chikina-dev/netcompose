package struct RecoveryScenario: Codable, Hashable, Sendable {
    package enum Operation: String, Codable, CaseIterable, Sendable {
        case up, start, stop, restart, down, shutdown, rollback, releaseSubnet
    }

    package enum Effect: String, Codable, CaseIterable, Sendable {
        case inspect, reset, prepare, attach, activate, commit, abort, detach, release, restore, declare
        case unpack, launch, stop, advance
        case stopProgress, stopConfirmed, restartIntent, resolveRestart, activateRecord, deletingRecord
        case inventory, reservations, abortIntent, abortConfirmed, subnetConfirmed
        case admission, registerDisk, stopIntent, dispatch, decide, forgetDisk, finish
    }

    package enum Timing: String, Codable, CaseIterable, Sendable { case before, after }

    package struct Fault: Codable, Hashable, Sendable {
        package let effect: Effect
        package let timing: Timing
        var occurrence: Int? = nil
        package var ordinal: Int { occurrence ?? 1 }
    }

    package enum Step: String, Codable, Sendable {
        case perform, interruptRecovery, recover, verifyAgain
        case status, preview, inspect, staleDetach, repeatStop
    }

    package enum Outcome: String, Codable, Sendable { case absent, stopped, running }

    package let operation: Operation
    package let primary: Fault
    package let secondary: Fault?
    package let outcome: Outcome
    package private(set) var steps: [Step]
    package private(set) var seed: UInt64?

    package var coldStart: Bool { secondary?.effect == .reset || operation == .shutdown }
    package var expectsCommit: Bool { primary.effect == .commit || primary.effect == .finish }

    package var id: String {
        let extra =
            secondary.map { fault in
                let suffix = fault.ordinal == 1 ? "" : "-\(fault.ordinal)"
                return "\(fault.effect)-\(fault.timing)\(suffix)"
            } ?? "none"
        return "\(operation)-\(primary.effect)-\(primary.timing)-\(extra)"
    }

    private init(_ operation: Operation, _ fault: Fault, _ extra: Fault?, _ outcome: Outcome) {
        self.operation = operation
        self.primary = fault
        self.secondary = extra
        self.outcome = outcome
        steps = [.perform]
        if extra != nil || operation == .shutdown { steps.append(.interruptRecovery) }
        steps += [.recover, .verifyAgain]
    }

    private static func faults(_ effects: [Effect]) -> [Fault] {
        effects.flatMap { effect in Timing.allCases.map { Fault(effect: effect, timing: $0) } }
    }

    package init(_ network: NetworkFailure) {
        let effect: Effect =
            switch network.boundary {
            case .prepare: .prepare
            case .attach: .attach
            case .activate: .activate
            case .commit: .commit
            }
        let primary = Fault(effect: effect, timing: network.timing == .beforeApply ? .before : .after)
        let extra: Fault? =
            switch network.recovery {
            case .uninterrupted: nil
            case .inspectBefore: Fault(effect: .inspect, timing: .before)
            case .inspectAfter: Fault(effect: .inspect, timing: .after)
            case .resetBefore: Fault(effect: .reset, timing: .before)
            case .resetAfter: Fault(effect: .reset, timing: .after)
            }
        self.init(.up, primary, extra, network.committed ? .stopped : .absent)
    }

    package static let lostProcessStart = Self(
        .restart,
        Fault(effect: .launch, timing: .after),
        nil,
        .running
    )

    private static let primaryCases: [Self] = {
        var cases = [Self]()
        func include(_ operation: Operation, _ points: [Effect], _ outcome: Outcome) {
            cases += faults(points).map { Self(operation, $0, nil, outcome) }
        }

        include(.up, [.admission, .unpack, .registerDisk, .launch, .decide], .absent)
        include(.up, [.activateRecord, .inventory, .reservations], .absent)
        include(.up, [.finish], .stopped)
        include(.start, [.admission, .launch, .attach, .activate, .decide], .stopped)
        include(.start, [.activateRecord], .stopped)
        include(.start, [.finish], .running)
        include(.rollback, [.abort, .release, .abortIntent, .abortConfirmed], .absent)
        include(.stop, [.stop, .detach, .stopIntent, .stopProgress, .stopConfirmed], .stopped)
        include(.restart, [.admission, .inspect, .stop, .detach, .dispatch, .decide, .finish], .running)
        include(.restart, [.restartIntent, .activateRecord], .running)
        include(.restart, [.launch, .attach, .activate], .stopped)
        include(.down, [.admission, .inspect, .prepare], .running)
        include(
            .down,
            [.stop, .stopIntent, .stopProgress, .stopConfirmed, .deletingRecord, .inventory, .decide],
            .stopped
        )
        include(.down, [.commit, .detach, .forgetDisk, .finish], .absent)
        include(.shutdown, [.detach, .release], .stopped)
        include(.releaseSubnet, [.declare, .subnetConfirmed], .absent)
        return cases + NetworkFailure.required.filter { $0.recovery == .uninterrupted }.map(Self.init)
    }()

    package static let required: [Self] = {
        let existing = Set(NetworkFailure.required.map(Self.init))
        var result = [Self]()
        for start in primaryCases {
            if !existing.contains(start) { result.append(start) }
            for site in start.faultSites.sites {
                for timing in Timing.allCases {
                    let extra = Fault(
                        effect: site.effect,
                        timing: timing,
                        occurrence: site.ordinal == 1 ? nil : site.ordinal
                    )
                    let scenario = Self(
                        start.operation,
                        start.primary,
                        extra,
                        start.outcome(after: site.effect)
                    )
                    if !existing.contains(scenario) { result.append(scenario) }
                }
            }
        }
        return result
    }()

    package static let repeatedStops: [Self] = primaryCases.filter { $0.operation == .stop }.map { initial in
        var scenario = initial
        scenario.steps = [.perform, .repeatStop, .recover, .verifyAgain]
        return scenario
    }

    package static func generate(seed: UInt64) -> Self {
        var random = seed
        func draw(_ count: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1
            return Int((random >> 32) % UInt64(count))
        }
        let choices = required + NetworkFailure.required.map(Self.init)
        var scenario = choices[draw(choices.count)]
        scenario.seed = seed
        let probes: [Step] = [.status, .preview, .inspect]
        for _ in 0..<draw(9) {
            scenario.steps.insert(probes[draw(probes.count)], at: draw(scenario.steps.count))
        }
        if scenario.operation == .stop && draw(2) == 1, let next = scenario.steps.firstIndex(of: .recover) {
            scenario.steps.insert(.repeatStop, at: next)
        }
        if scenario.operation == .restart && scenario.primary.effect == .stop,
            let next = scenario.steps.firstIndex(of: .verifyAgain)
        {
            scenario.steps.insert(.staleDetach, at: next)
        }
        return scenario
    }

    package func shorterCandidates() -> [Self] {
        steps.indices.compactMap { index in
            guard [.status, .preview, .inspect, .repeatStop, .staleDetach].contains(steps[index]) else {
                return nil
            }
            var copy = self
            copy.steps.remove(at: index)
            return copy
        }
    }
}
