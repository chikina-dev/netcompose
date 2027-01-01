/// Each step changes a group of durable facts in one transaction. The child
/// dies either before entry or after the write, without replying to its caller.
package struct DurableWrite: Codable, Sendable, Equatable {
    package enum Step: String, Codable, CaseIterable, Sendable {
        case admission, activation, finish
        case requestStop, confirmStop
        case requestRestart, dispatch, resolve
        case deferAbort, finishAbort
        case releaseSubnet, finishRelease
        case stageImage, finishImage
        case handoff, completeShutdown
    }

    package let step: Step
    package let timing: RecoveryScenario.Timing
    package var id: String { "\(step.rawValue)-\(timing.rawValue)" }
    package var rule: String {
        let fields = expected.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return "durableWrite/\(id) -> " + fields.joined(separator: ", ") + ", stable reread"
    }

    // The restart record progresses from absent through requested and
    // dispatched to absent. A wrong identity never matches any of these.
    package var expected: [String: Int] {
        let old = timing == .before ? 1 : 0
        let new = 1 - old
        switch step {
        case .admission: return ["transaction": new]
        case .activation: return ["operation": 1, "commit": new, "registered": new, "addresses": new]
        case .finish: return ["operation": old, "commit": 1, "registered": 1, "addresses": 1]
        case .requestStop: return ["manual": new, "unconfirmed": new]
        case .confirmStop: return ["manual": 1, "unconfirmed": old]
        case .requestRestart: return ["attempt": new, "target": new]
        case .dispatch: return ["attempt": 1 + new, "target": 1]
        case .resolve: return ["attempt": 2 * old, "target": 1]
        case .deferAbort: return ["transaction": old, "abort": new]
        case .finishAbort: return ["transaction": 0, "abort": old]
        case .releaseSubnet: return ["reservation": old, "release": new]
        case .finishRelease: return ["reservation": 0, "release": old]
        case .stageImage: return ["tag owner": new]
        case .finishImage: return ["tag owner": old]
        case .handoff: return ["handoff": new, "target": new]
        case .completeShutdown: return ["handoff": old, "target": old]
        }
    }

    package static let required = Step.allCases.flatMap { step in
        RecoveryScenario.Timing.allCases.map { Self(step: step, timing: $0) }
    }
}
