import Domain
import Foundation
import Session
import Synchronization

/// Bounded, text-only adapter for existing single-response clients.
/// The VM executes the same command path as a streaming client.
extension Controller {
    package func exec(_ arguments: [String]) async throws -> Output {
        let capture = CommandOutput()
        let session = SessionIO { data, error in capture.append(data, stderr: error) }
        defer { session.disconnect() }

        let code = try await execute(arguments, mode: .attached(session, input: .none))
        return try capture.output(code)
    }
}


private final class CommandOutput: Sendable {
    private let limit = 256 * 1024
    private let streams = Mutex((out: Data(), err: Data()))

    func append(_ data: Data, stderr: Bool) {
        streams.withLock { buffers in
            if stderr {
                buffers.err.append(data.prefix(max(0, limit + 1 - buffers.err.count)))
            } else {
                buffers.out.append(data.prefix(max(0, limit + 1 - buffers.out.count)))
            }
        }
    }

    func output(_ code: Int32) throws -> Output {
        try streams.withLock { buffers in
            guard buffers.out.count <= limit, buffers.err.count <= limit else {
                throw Problem("exec output exceeded 256 KiB per stream")
            }

            return Output(
                code: code,
                stdout: String(decoding: buffers.out, as: UTF8.self),
                stderr: String(decoding: buffers.err, as: UTF8.self)
            )
        }
    }
}
