/// The second fault must be reachable from the state left by the first.
package struct NetworkInterruption: Codable, Sendable, Equatable {
    package enum Point: String, Codable, CaseIterable, Sendable {
        case exclude, clearExclusion, retire, reconnect, builderDetach, builderRelease
        case inspect, detach, release, reset
    }

    package struct Cut: Codable, Sendable, Equatable {
        package let point: Point
        package let timing: RecoveryScenario.Timing
        var label: String { "\(point.rawValue)-\(timing.rawValue)" }

        var followups: [Point] {
            switch point {
            case .exclude, .clearExclusion: [.clearExclusion]
            case .retire: [.reset, .inspect]
            case .reconnect: timing == .before ? [.reconnect] : [.inspect]
            case .builderDetach: timing == .before ? [.inspect, .detach, .release] : [.inspect, .release]
            case .builderRelease: timing == .before ? [.inspect, .release] : [.inspect]
            case .inspect, .detach, .release, .reset: []
            }
        }
    }

    package let first: Cut
    package let second: Cut?
    package var cuts: [Cut] { [first, second].compactMap { $0 } }
    package var id: String { "\(first.label)-\(second?.label ?? "none")" }
    package var rule: String {
        "interruption/\(id) -> faults=\(cuts.count), no stale resources, second recovery idle"
    }

    package static let required: [Self] = {
        var result = [Self]()
        for point in Point.allCases {
            for timing in RecoveryScenario.Timing.allCases {
                let first = Cut(point: point, timing: timing)
                guard !first.followups.isEmpty else { continue }
                result.append(Self(first: first, second: nil))
                for next in first.followups {
                    for fault in RecoveryScenario.Timing.allCases {
                        result.append(Self(first: first, second: Cut(point: next, timing: fault)))
                    }
                }
            }
        }
        return result
    }()
}
