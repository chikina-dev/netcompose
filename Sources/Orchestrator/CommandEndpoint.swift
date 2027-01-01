import Domain
import Foundation
import Session

/// The listener owns subscriptions, not the execution environment.
/// Its stored values cannot be downcast to a daemon or a runtime.
package struct CommandEndpoint: Sendable {
    package let submit: @Sendable (any CommandInput, AsyncStream<UUID>.Continuation?) async -> Output
    package let result: @Sendable (UUID) async -> Output
    package let streams: StreamEndpoint
}

package struct StreamEndpoint: Sendable {
    package let open: @Sendable (SessionIO, Bool) async throws -> UUID
    package let close: @Sendable (UUID, SessionIO) async -> Void

    package let launch: @Sendable (any CommandInput) async -> (Output, LogSelection?)
    package let finish: @Sendable (Output, String?) async throws -> Int32
    package let attach: @Sendable (LogSelection, [String: UUID], SessionIO) async -> Task<Void, Error>
    package let logs: @Sendable (any CommandInput) async throws -> LogSelection
    package let execute: @Sendable (any CommandInput, SessionIO) async throws -> Int32
}


extension Daemon {
    package nonisolated var endpoint: CommandEndpoint {
        CommandEndpoint(
            submit: { await self.handle($0, registrations: $1) },
            result: { await self.observeResult($0) },
            streams: StreamEndpoint(
                open: { try await self.beginStream($0, attached: $1) },
                close: { await self.endStream($0, io: $1) },
                launch: { await self.foregroundLaunch($0) },
                finish: { try await self.finishForeground($0, failure: $1) },
                attach: { await self.observeAttachment($0, identities: $1, io: $2) },
                logs: { try await self.logSelection(for: $0) },
                execute: { try await self.executeAttached($0, io: $1) }
            )
        )
    }
}
