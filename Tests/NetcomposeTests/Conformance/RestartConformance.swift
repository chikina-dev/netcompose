import Foundation
import Testing

extension ModelGraph where N == RestartState {
    func checkRace() throws {
        let root = try start(
            "published",
            observed: RestartState.View(
                tries: 0,
                launches: 1,
                running: true,
                saved: false,
                manual: false,
                scheduled: false,
                handoff: false
            )
        )
        let armed = try step(root, ModelEvent(.exit7)) { $0.scheduled && $0.saved }
        let choices = try step(armed, ModelEvent(.stopAndDeadline, .raced)) { $0.manual && !$0.running }
        guard choices.count == 2 else { throw ModelViolation.invalid("lost alternative") }
        for n in 0...1 {
            let one = try step(choices, ModelEvent(.read)) { $0.tries == n && $0.launches == n + 1 }
            guard one.count == 1 else { throw ModelViolation.invalid("failed to narrow") }
            try mustReject { _ = try step(one, ModelEvent(.read)) { $0.tries != n } }
        }
        try mustReject { _ = try step(choices, ModelEvent(.read)) { $0.tries == 0 && $0.launches == 2 } }
        try mustReject { _ = try step(choices, ModelEvent(.dispatch)) { _ in true } }
        try mustReject { _ = try step(armed, ModelEvent(.dispatch, .before)) { $0.tries == 1 } }
    }
}

private func mustReject(_ operation: () throws -> Void) throws {
    do { try operation() } catch is ModelViolation { return }
    throw ModelViolation.invalid("accepted a forbidden history")
}

extension ModelConformance {
    @Test func restart() async throws {
        let folder = try directory
        let graph = try ModelGraph<RestartState>.load(from: folder)
        try graph.checkRace()
        let capture: RestartCapture
        if let trace = ProcessInfo.processInfo.environment["NETCOMPOSE_RESTART_TRACE"], !trace.isEmpty {
            let data = try Data(contentsOf: URL(fileURLWithPath: trace))
            capture = try ModelInput.decode(RestartCapture.self, from: data)
        } else {
            capture = try await graph.recordRestart()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            let output = folder.appendingPathComponent("restart-trace.json")
            try encoder.encode(capture).write(to: output, options: .atomic)
            print("Restart trace saved at \(output.path)")
        }
        try graph.verify(capture)
    }
}
