package enum ObligationInvariant: String, CaseIterable, Codable, Error, Sendable {
    case exclusive = "I1"
    case retained = "I2"
    case transferred = "I3"
    case progress = "I4"
    case complete = "I5"
    case authorized = "I6"
    case isolated = "I7"
}


/// One independently specified set of observations per obligation counterexample.
/// The identifier is stable across refactors of the concrete test fixture.
package enum ObligationScenario: String, CaseIterable, Codable, Sendable {
    case partialStop = "01-partial-stop"
    case foreignStop = "02-foreign-stop"
    case damagedRetirement = "03-damaged-retirement"
    case expiredStop = "04-expired-stop"
    case closingStream = "05-closing-stream"
    case missingMetadata = "06-missing-metadata"
    case retiredSibling = "07-retired-sibling"
    case isolatedRetry = "08-isolated-retry"
    case interruptedExit = "09-interrupted-exit"
    case releaseWrite = "10-release-write"
    case lostDefinition = "11-lost-definition"
    case missingRetirement = "12-missing-retirement"

    package var facts: [ObservationContract.Fact] {
        let expected: [String: Int]
        switch self {
        case .partialStop:
            expected = [
                "exit code": 2, "healthy stopped": 1, "named unresolved": 1,
                "stop saved": 1, "cold launches": 0,
            ]
        case .foreignStop:
            expected = ["wrong launches": 0, "independent running": 1, "independent launches": 1]
        case .damagedRetirement:
            expected = [
                "startup succeeded": 1, "independent running": 1, "disk preserved": 1,
                "work visible": 1,
            ]
        case .expiredStop:
            expected = ["caller pending": 1, "target stopped": 1, "stop saved": 1]
        case .closingStream:
            expected = ["shutdown succeeded": 1, "late stops": 0, "manual stop": 0, "cold launches": 1]
        case .missingMetadata:
            expected = ["reported failure": 1, "guest stopped": 1, "unsaved stop": 1, "stop saved": 1]
        case .retiredSibling:
            expected = ["exit code": 0, "local stopped": 1, "app stopped": 1]
        case .isolatedRetry:
            expected = ["new launches": 0, "attempts": 0, "still isolated": 1]
        case .interruptedExit:
            expected = ["cold launches": 1, "attempts": 1, "running": 1]
        case .releaseWrite:
            expected = [
                "attempts": 0, "owned": 1, "scheduled": 1, "reported": 1,
                "released": 1, "record cleared": 1,
            ]
        case .lostDefinition:
            expected = ["owned": 1, "scheduled": 1, "reported": 1, "recovered launches": 1, "outstanding": 0]
        case .missingRetirement:
            expected = ["work visible": 1, "disk preserved": 1, "reported": 1]
        }

        return [.init("setup", "reached", 1)]
            + expected.sorted { $0.key < $1.key }.map {
                .init("result", $0.key, $0.value)
            }
    }

    private var origin: String {
        switch self {
        case .foreignStop, .damagedRetirement, .missingRetirement: "constructed"
        default: "executed"
        }
    }

    package var rule: String {
        let checks = facts.map { "\($0.step).\($0.name)=\($0.value)" }
        return "boundary/\(origin)/obligations/\(rawValue) -> " + checks.joined(separator: ", ")
    }
}


extension ObligationScenario {
    /// Tie the invariant to the existing executable contract. These checks
    /// share the scenario's result, including missing observations.
    package var invariants: [ObligationInvariant] {
        switch self {
        case .partialStop: [.complete, .isolated]
        case .foreignStop: [.authorized, .isolated]
        case .damagedRetirement: [.isolated]
        case .expiredStop: [.retained, .progress]
        case .closingStream: [.retained, .transferred]
        case .missingMetadata: [.retained, .authorized]
        case .retiredSibling: [.complete]
        case .isolatedRetry: [.exclusive, .authorized]
        case .interruptedExit, .releaseWrite, .lostDefinition: [.retained, .progress]
        case .missingRetirement: [.retained, .authorized]
        }
    }

    package var invariantRules: [String] {
        invariants.map { "boundary/\(origin)/invariant/\($0.rawValue)/\(rawValue)" }
    }
}
