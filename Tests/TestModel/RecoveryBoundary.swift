/// Words in this model describe the requests and the interruption point.
/// The executor decides how to drive the daemon or stage durable records.
package enum RecoveryBoundary: Codable, Sendable, Equatable {
    package enum RestartEvent: String, Codable, CaseIterable, Sendable {
        case wrongAttempt, missingBinding, exitSuccess, deadlineFirst, recoveryFirst, manualStop
    }
    package enum RemovalCut: String, Codable, CaseIterable, Sendable {
        case before, reserved, moved, purged, finished

        package var exhausted: Bool { self != .before && self != .finished }
    }

    package enum Damage: String, Codable, CaseIterable, Sendable { case index, config, missingIndex }
    package enum ShutdownStep: String, Codable, CaseIterable, Sendable {
        case guests, network, networkProcess
    }
    package enum Writer: String, Codable, CaseIterable, Sendable { case declaration, local }
    package enum Cut: String, Codable, CaseIterable, Sendable {
        case neither, declaration, local, bothDeclarationFirst, bothLocalFirst

        package var decisions: [Writer] {
            switch self {
            case .neither: []
            case .declaration: [.declaration]
            case .local: [.local]
            case .bothDeclarationFirst: [.declaration, .local]
            case .bothLocalFirst: [.local, .declaration]
            }
        }
    }

    case replacement(RestartEvent, RecoveryScenario.Timing)
    case sibling(Damage)
    case handoff(ShutdownStep)
    case receipt(ShutdownStep, writable: Bool)
    case diskBudget
    case removalCrash(RemovalCut)
    case concurrent(Writer)
    case interrupted(Writer, Cut, cold: Bool)

    package static let required: [Self] = {
        var inputs = Damage.allCases.map(Self.sibling) + [.diskBudget]
        inputs += RemovalCut.allCases.map(Self.removalCrash)
        for event in RestartEvent.allCases {
            for timing in RecoveryScenario.Timing.allCases { inputs.append(.replacement(event, timing)) }
        }
        for step in ShutdownStep.allCases {
            inputs += [.handoff(step), .receipt(step, writable: false), .receipt(step, writable: true)]
        }
        for writer in Writer.allCases {
            inputs.append(.concurrent(writer))
            for cut in Cut.allCases {
                inputs += [.interrupted(writer, cut, cold: false), .interrupted(writer, cut, cold: true)]
            }
        }
        return inputs
    }()

    package var id: String {
        switch self {
        case .replacement(let event, let timing): "replacement-\(event)-\(timing)"
        case .sibling(let damage): "sibling-\(damage)"
        case .handoff(let step): "handoff-\(step)"
        case .receipt(let step, let writable): "receipt-\(step)-\(writable)"
        case .diskBudget: "disk-budget"
        case .removalCrash(let cut): "removal-crash-\(cut)"
        case .concurrent(let first): "concurrent-\(first)"
        case .interrupted(let first, let cut, let cold): "interrupted-\(first)-\(cut)-\(cold)"
        }
    }

    package var rule: String {
        let expectation: String
        let origin: String
        switch self {
        case .replacement(let event, _):
            origin = "executed"
            switch event {
            case .wrongAttempt, .missingBinding: expectation = "block until verified, launches=2"
            case .exitSuccess, .manualStop: expectation = "inactive, launches=2"
            case .deadlineFirst, .recoveryFirst: expectation = "retry once, launches=3"
            }
        case .sibling:
            origin = "executed"
            expectation = "worker survives repair, dependent blocked"
        case .receipt(_, let writable):
            origin = "executed"
            expectation = writable ? "pending" : "unconfirmed"
        case .removalCrash(let cut):
            origin = "constructed"
            expectation = "pending=\(cut.exhausted), manual=1, no remaining disk"
        case .handoff, .diskBudget:
            origin = "constructed"
            expectation = "automatic limit=3, manual recovery available"
        case .concurrent:
            origin = "executed"
            expectation = "disjoint commit before resume, launches=3"
        case .interrupted:
            origin = "constructed"
            expectation = "preserve both decisions, no launches, recover twice"
        }
        return "boundary/\(origin)/\(id) -> \(expectation)"
    }
}
