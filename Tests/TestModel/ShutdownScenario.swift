package struct ShutdownScenario: Codable, Hashable, Sendable {
    package enum Boundary: String, Codable, CaseIterable, Sendable {
        case prepare, attach, activate, commit, abort, detach, release, declare, restore, reset, inspect
    }

    package let boundary: Boundary
    package let pause: RecoveryScenario.Timing
    package let loseReply: Bool

    package var rule: String {
        "shutdown/\(boundary)/\(pause)/lost=\(loseReply) -> drained=true repeat=false"
    }

    package static let required = Boundary.allCases.flatMap { point in
        RecoveryScenario.Timing.allCases.flatMap { pause in
            [false, true].map { Self(boundary: point, pause: pause, loseReply: $0) }
        }
    }
}
