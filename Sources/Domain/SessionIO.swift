import Foundation
import Synchronization

public enum SessionInput: Codable, Sendable {
    case bytes(Data)
    case resize(UInt16, UInt16)
    case eof
    case disconnected
}


/// EOF closes stdin only. Disconnect ends the whole session, even if there
/// is no room left for another message in the input queue.
public final class SessionIO: Sendable {
    public let write: @Sendable (Data, Bool) throws -> Void

    private let closed = Mutex(false)
    private let input: AsyncStream<SessionInput>
    private let events: AsyncStream<SessionInput>.Continuation

    public init(write: @escaping @Sendable (Data, Bool) throws -> Void) {
        (input, events) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
        self.write = write
    }

    public var disconnected: Bool { closed.withLock { $0 } }


    package func receive(_ event: SessionInput) -> Bool {
        if case .disconnected = event { return false }
        guard case .enqueued = events.yield(event) else { return false }
        return true
    }

    package func disconnect() {
        closed.withLock { $0 = true }
        events.finish()
    }


    public func consume(_ handle: (SessionInput) async -> Void) async {
        for await event in input {
            if disconnected || Task.isCancelled { break }
            await handle(event)
        }

        if disconnected && !Task.isCancelled { await handle(.disconnected) }
    }
}


public struct Output: Codable, Sendable {
    public let identities: [String: UUID]?
    public let code: Int32
    public let stdout: String
    public let stderr: String

    public init(
        code: Int32 = 0,
        stdout: String = "",
        stderr: String = "",
        identities: [String: UUID]? = nil
    ) {
        self.identities = identities
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
    }
}
