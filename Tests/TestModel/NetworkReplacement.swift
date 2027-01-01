package struct NetworkReplacement: Codable, Equatable, Sendable {
    package enum Arrival: String, CaseIterable, Codable, Sendable {
        case beforeReconnect, duringReconnect, afterReconnect, afterStart
    }

    package let arrival: Arrival
    package let interrupted: RecoveryScenario.Timing?
    package var id: String { "\(arrival)-\(interrupted?.rawValue ?? "none")" }
    package var rule: String {
        "replacement/\(id) -> blocked while unavailable, fixed address, retired request rejected"
    }
    package static let required = Arrival.allCases.flatMap { arrival in
        ([nil] + RecoveryScenario.Timing.allCases.map(Optional.some)).map {
            Self(arrival: arrival, interrupted: $0)
        }
    }
}
