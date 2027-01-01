import Foundation
import Synchronization

public enum SessionInput: Codable, Sendable {
    case bytes(Data)
    case resize(UInt16, UInt16)
    case eof
    case disconnected
}


package enum SessionControl: Sendable {
    case resize(UInt16, UInt16)
    case disconnected
}


/// Each credit covers one frame. Short reads consume a whole slot, so both
/// the byte count and the number of queued allocations have a fixed bound.
package final class SessionStdin: Sendable {
    package static let frameSize = 16 * 1024
    package static let window = 16

    private enum State {
        case waiting
        case open(available: Int)
        case finished
    }

    private let state = Mutex(State.waiting)
    private let buffer = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(window))
    private let grant: @Sendable (Int) throws -> Void

    package init(grant: @escaping @Sendable (Int) throws -> Void) {
        self.grant = grant
    }

    func receive(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty, bytes.count <= Self.frameSize else { return false }
        return state.withLock { phase in
            guard case .open(let available) = phase, available > 0 else { return false }
            phase = .open(available: available - 1)
            guard case .enqueued = buffer.continuation.yield(bytes) else { return false }
            return true
        }
    }

    func finish() {
        state.withLock { $0 = .finished }
        buffer.continuation.finish()
    }


    /// The VM relay asks for the next frame only after writing the previous one.
    func next() async throws -> Data? {
        let credits = state.withLock { phase -> Int in
            switch phase {
            case .waiting:
                phase = .open(available: Self.window)
                return Self.window
            case .open(let available):
                phase = .open(available: available + 1)
                return 1
            case .finished:
                return 0
            }
        }

        if credits > 0 { try grant(credits) }
        var iterator = buffer.stream.makeAsyncIterator()
        return await iterator.next()
    }
}
