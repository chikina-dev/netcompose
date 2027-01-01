package struct NetworkFailure: Sendable, Hashable {
    package enum Boundary: String, CaseIterable, Sendable { case prepare, attach, activate, commit }
    package enum Timing: String, CaseIterable, Sendable { case beforeApply, afterApply }
    package enum Recovery: String, CaseIterable, Sendable {
        case uninterrupted, inspectBefore, inspectAfter, resetBefore, resetAfter
    }

    package let boundary: Boundary
    package let timing: Timing
    package let recovery: Recovery

    package var committed: Bool { boundary == .commit }
    package var restartsManager: Bool { recovery == .resetBefore || recovery == .resetAfter }

    package static let required = Boundary.allCases.flatMap { boundary in
        Timing.allCases.flatMap { timing in
            Recovery.allCases.map { Self(boundary: boundary, timing: timing, recovery: $0) }
        }
    }
}
