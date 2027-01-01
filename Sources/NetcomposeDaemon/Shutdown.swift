import Foundation
import Lifecycle
import LocalAPI
import Orchestrator
import Persistence

/// A pending receipt is valid only after recovery can find the unfinished step.
/// If persistence fails, leave the receipt empty so the caller reports failure.
struct ShutdownSequence {
    let home: URL
    let listener: Listener

    func finish(
        guests: () async throws -> Void,
        network: () async throws -> Void,
        stopNetwork: () throws -> Void
    ) async throws {
        listener.close()
        let storage = ServiceHome(home)
        var phase = ShutdownPhase.guests
        do {
            try await guests()
            phase = .network
            try await network()
            phase = .networkProcess
            try stopNetwork()
        } catch {
            try storage.recordShutdown(phase)
            try listener.completeShutdown(pending: true)
            throw error
        }

        try listener.completeShutdown(pending: storage.hasPendingWork())
    }
}
