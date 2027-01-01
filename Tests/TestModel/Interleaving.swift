package enum Interleaving: Codable, Sendable, Equatable {
    package enum Restart: String, Codable, CaseIterable, Sendable {
        case admission, detached, dispatched, activated, completed
        package var sent: Bool { self != .admission && self != .detached }
    }
    package enum Removal: String, Codable, CaseIterable, Sendable {
        case beforeDecision, decided, recreated
    }
    case stop(Restart)
    case remove(Removal, loseReply: Bool)

    package static let required =
        Restart.allCases.map(Self.stop)
        + Removal.allCases.flatMap { stage in [false, true].map { Self.remove(stage, loseReply: $0) } }

    package var id: String {
        switch self {
        case .stop(let stage): "restart-stop-\(stage)"
        case .remove(let stage, let lost): "down-\(stage)-lost-\(lost)"
        }
    }

    package var rule: String {
        switch self {
        case .stop(let stage): "race/\(id) -> stopped, requests=\(stage.sent ? 3 : 2), peer retained"
        case .remove: "race/\(id) -> decision respected, replacement retained"
        }
    }
}


package struct StopCrash: Codable, Equatable, Sendable {
    package let stage: Interleaving.Restart
    package let recorded: Bool

    package var resume: Bool { !recorded && stage == .detached }
    package var id: String { "\(stage)-\(recorded ? "after" : "before")" }
    package var rule: String {
        "stopCrash/\(id) -> manual=\(recorded), restart requests=\(resume ? 1 : 0)"
    }

    package static let required = Interleaving.Restart.allCases.flatMap { stage in
        [false, true].map { Self(stage: stage, recorded: $0) }
    }
}
