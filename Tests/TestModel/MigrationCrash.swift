package struct MigrationCrash: Codable, Sendable, Equatable {
    package enum Action: String, CaseIterable, Codable, Sendable {
        case copyDisk, copyOutput, copyError, publish
        case removeConfig, removeDisk, removeError, removeOutput

        package var switched: Bool {
            switch self {
            case .copyDisk, .copyOutput, .copyError, .publish: false
            case .removeConfig, .removeDisk, .removeError, .removeOutput: true
            }
        }
    }

    package let action: Action
    package let timing: RecoveryScenario.Timing
    package let retry: RecoveryScenario.Timing?
    package var id: String { "\(action)-\(timing)-\(retry?.rawValue ?? "none")" }
    package var rule: String {
        "migrationCrash/\(id) -> switched=\(action.switched), copies verified, no orphan staging"
    }
    package var second: StorageScenario.Cut? {
        retry.map { StorageScenario.Cut(point: action.switched ? .cleanup : .plan, timing: $0) }
    }
    package static let required = Action.allCases.flatMap { action in
        RecoveryScenario.Timing.allCases.flatMap { timing in
            ([nil] + RecoveryScenario.Timing.allCases.map(Optional.some)).map {
                Self(action: action, timing: timing, retry: $0)
            }
        }
    }
}
