import Darwin
import Foundation
import Testing

@testable import Persistence

extension AtomicBoundary {
    func interrupt(at point: Self) {
        guard self == point else { return }
        kill(getpid(), SIGKILL)
        while true { pause() }
    }
}

@Suite struct DatabaseCrashTests {
    @Test(arguments: AtomicBoundary.allCases)
    func reopenAfterProcessDeath(_ boundary: AtomicBoundary) async throws {
        try await RecordedScenario.atomicity(boundary).verify()
    }

    func runAtomicity(_ boundary: AtomicBoundary, trace: inout RecordedTrace) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let db = Database(home: home)
        let decision = Key<Int>("transaction", "decision")
        let work = Key<Int>("transaction", "remaining")
        try db.update { rows in
            try rows.put(decision, 0)
            try rows.put(work, 0)
        }

        trace.mark(boundary.rawValue)
        try await #require(processExitsWith: .signal(SIGKILL)) {
            [home = home as URL, boundary = boundary as AtomicBoundary] in
            let child = Database(home: home)
            boundary.interrupt(at: .before)
            try child.update { rows in
                try rows.put(Key<Int>("transaction", "decision"), 1)
                boundary.interrupt(at: .betweenWrites)
                try rows.put(Key<Int>("transaction", "remaining"), 1)
                boundary.interrupt(at: .beforeCommit)
            }
            boundary.interrupt(at: .afterCommit)
        }

        let expected = boundary == .afterCommit ? 1 : 0
        let reopened = try db.read { try [$0.get(decision), $0.get(work)] }
        trace.mark("reopen")
        trace.check("decision", expected: expected, actual: reopened[0] ?? -1)
        trace.check("remaining", expected: expected, actual: reopened[1] ?? -1)
    }
}
