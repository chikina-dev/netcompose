package struct GuestScenario: Codable, Hashable, Sendable {
    package enum Action: String, Codable, CaseIterable, Sendable {
        case create, publish, startProcess, stop, detach
    }

    package struct Cut: Codable, Hashable, Sendable {
        package let action: Action
        package let timing: RecoveryScenario.Timing
        var label: String { "\(action.rawValue)-\(timing.rawValue)" }
    }

    package let startup: Cut
    package let cleanup: Cut?
    package var id: String { "\(startup.label)-\(cleanup?.label ?? "none")" }
    package var rule: String { "guest/\(id) -> retained=\(cleanup != nil) recovered=true" }

    package static let required: [Self] = {
        func cuts(_ actions: [Action]) -> [Cut] {
            actions.flatMap { action in
                RecoveryScenario.Timing.allCases.map { Cut(action: action, timing: $0) }
            }
        }
        let recovery: [Cut?] = [nil] + cuts([.stop, .detach])
        return cuts([.create, .publish, .startProcess]).flatMap { primary in
            recovery.map { Self(startup: primary, cleanup: $0) }
        }
    }()

    package var expectedOrder: [Action] {
        var order = Array(Action.allCases.prefix { $0 != startup.action })
        order += [startup.action, .stop]
        if cleanup?.action != .stop { order.append(.detach) }
        return order
    }
}
