/// After an SQL abort the writer is reopened from the last committed phase.
/// Earlier phases can only fail again if the first attempt did not commit them.
package struct StorageScenario: Codable, Sendable, Equatable {
    package enum Point: String, CaseIterable, Codable, Sendable {
        case plan, project, container, reservations, publish, cleanup
        case stageImage, finishImage

        package var migration: Bool {
            switch self {
            case .stageImage, .finishImage: false
            default: true
            }
        }

        var retry: [Point] {
            switch self {
            case .plan, .project, .container, .reservations, .publish:
                [.plan, .project, .container, .reservations, .publish, .cleanup]
            case .cleanup: [.cleanup]
            case .stageImage: [.stageImage, .finishImage]
            case .finishImage: [.finishImage]
            }
        }
    }

    package struct Cut: Codable, Sendable, Equatable {
        package let point: Point
        package let timing: RecoveryScenario.Timing
        package var label: String { "\(point.rawValue)-\(timing.rawValue)" }
    }

    package let first: Cut
    package let second: Cut?
    package var faults: [Cut] { [first, second].compactMap { $0 } }
    package var id: String { "\(first.label)-\(second?.label ?? "none")" }

    package var rule: String {
        let operation = first.point.migration ? "migration" : "down-rmi"
        return "storage/\(operation)/\(id) -> interrupted=\(faults.count) recover=1 idempotent=true"
    }

    private static func cuts(_ points: [Point]) -> [Cut] {
        points.flatMap { point in
            RecoveryScenario.Timing.allCases.map { Cut(point: point, timing: $0) }
        }
    }

    package static let required: [Self] = cuts(Point.allCases).flatMap { first in
        [Self(first: first, second: nil)]
            + cuts(first.point.retry).map { Self(first: first, second: $0) }
    }
}
