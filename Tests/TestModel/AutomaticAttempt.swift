/// Start with a single slot left. Delivery is controlled by the parent, which
/// can retain the request when the writing process has already died.
package struct AutomaticAttempt: Codable, Equatable, Sendable {
    package enum Work: String, CaseIterable, Codable, Sendable {
        case commit, abort, release, allocation, shutdown
    }

    package enum Cut: String, CaseIterable, Codable, Sendable {
        case beforeReservation, reserved, sent, applied, saved

        package var dispatched: Bool { self == .sent || acknowledged }
        package var acknowledged: Bool { self == .applied || self == .saved }
    }

    package let work: Work
    package let cut: Cut
    package var id: String { "\(work)-\(cut)" }
    package var rule: String {
        "attempt/\(id) -> reserved=\(cut != .beforeReservation), applied=\(cut.acknowledged), saved=\(cut == .saved), recover=1"
    }
    package static let required = Work.allCases.flatMap { work in
        Cut.allCases.map { Self(work: work, cut: $0) }
    }
}
