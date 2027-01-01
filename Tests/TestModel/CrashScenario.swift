package struct CrashScenario: Codable, Hashable, Sendable {
    package enum Cut: String, CaseIterable, Codable, Sendable {
        case stopSaved, restartRequested, launchRecorded
        case deletionRequested, deletionDecided, diskMoved, diskPurged
    }

    package enum Interruption: String, CaseIterable, Codable, Sendable {
        case none, beforeFinish, afterFinish, resetFailed
    }

    package let cut: Cut
    package let interruption: Interruption
    package var id: String { "\(cut)-\(interruption)" }

    package var removesDisk: Bool {
        switch cut {
        case .deletionDecided, .diskMoved, .diskPurged: true
        default: false
        }
    }

    package static let required = Cut.allCases.flatMap { cut in
        Interruption.allCases.compactMap { interruption -> Self? in
            if cut == .stopSaved && [.beforeFinish, .afterFinish].contains(interruption) { return nil }
            return Self(cut: cut, interruption: interruption)
        }
    }
}
