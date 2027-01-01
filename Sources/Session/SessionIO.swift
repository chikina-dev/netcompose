import Foundation
import Synchronization

/// EOF closes stdin only. Disconnect ends the whole session, even if there
/// is no room left for another message in the input queue.
public final class SessionIO: Sendable {
    private let writer: @Sendable (Data, Bool) throws -> Void

    private enum Connection {
        case open
        case active(@Sendable () -> Void)
        case closed
    }

    package enum AttachmentEnd: Sendable {
        case completed, client, shutdown
    }

    // One attached reader, one terminal event. Retain a disconnect even if it
    // arrives while the launch is still publishing the identities to follow.
    private let attachment = AsyncStream<AttachmentEnd>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let connection = Mutex(Connection.open)
    private let stdin: SessionStdin?
    private let controls = AsyncStream<SessionControl>.makeStream(bufferingPolicy: .bufferingNewest(1))

    package init(stdin: SessionStdin? = nil, write: @escaping @Sendable (Data, Bool) throws -> Void) {
        self.stdin = stdin
        self.writer = write
    }

    public var disconnected: Bool {
        connection.withLock {
            if case .closed = $0 { return true }
            return false
        }
    }


    /// Cancellation ends with the operation. A committed result must still
    /// reach its caller so it can clean up on a concurrent disconnect.
    package func whileConnected<Value: Sendable>(
        _ operation: @escaping @Sendable () async -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let task = try connection.withLock { state in
            guard case .open = state else { throw CancellationError() }
            let task = Task { await operation() }
            state = .active { task.cancel() }
            return task
        }
        defer {
            connection.withLock { state in
                if case .active = state { state = .open }
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }


    public func write(_ data: Data, _ stderr: Bool) throws {
        do {
            try writer(data, stderr)
        } catch {
            disconnect()
            throw error
        }
    }

    // The client may stop reading even the first foreground status line.
    @concurrent
    package func send(_ output: Output) async throws {
        if !output.stdout.isEmpty { try write(Data(output.stdout.utf8), false) }
        if !output.stderr.isEmpty { try write(Data(output.stderr.utf8), true) }
    }

    package func receive(_ event: SessionInput) -> Bool {
        guard !disconnected else { return false }
        switch event {
        case .bytes(let bytes): return stdin?.receive(bytes) == true
        case .eof:
            stdin?.finish()
            return true
        case .resize(let columns, let rows):
            controls.continuation.yield(.resize(columns, rows))
            return true
        case .disconnected: return false
        }
    }

    package var attachmentEnd: AsyncStream<AttachmentEnd> { attachment.stream }

    package func finishAttachment(_ reason: AttachmentEnd) {
        connection.withLock { _ in
            attachment.continuation.yield(reason)
            attachment.continuation.finish()
        }
    }

    package func disconnect(forShutdown: Bool = false) {
        let previous = connection.withLock { state in
            defer { state = .closed }
            attachment.continuation.yield(forShutdown ? .shutdown : .client)
            attachment.continuation.finish()
            return state
        }
        if case .active(let cancel) = previous { cancel() }
        stdin?.finish()
        controls.continuation.finish()
    }


    package func standardInput() -> AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in
            guard !disconnected, !Task.isCancelled else { return nil }
            do {
                let bytes = try await stdin?.next()
                return disconnected ? nil : bytes
            } catch {
                disconnect()
                return nil
            }
        })
    }

    package func consumeControl(_ handle: (SessionControl) async -> Void) async {
        for await event in controls.stream {
            if disconnected || Task.isCancelled { break }
            await handle(event)
        }

        if disconnected && !Task.isCancelled { await handle(.disconnected) }
    }
}


public struct Output: Codable, Sendable {
    public let operationID: UUID?
    public let identities: [String: UUID]?
    public let code: Int32
    public let stdout: String
    public let stderr: String

    public init(
        code: Int32 = 0,
        stdout: String = "",
        stderr: String = "",
        identities: [String: UUID]? = nil,
        operationID: UUID? = nil
    ) {
        self.operationID = operationID
        self.identities = identities
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
    }
}
