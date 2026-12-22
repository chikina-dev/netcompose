import Containerization
import Domain
import Foundation
import Orchestrator

struct GuestProcess {
    let container: LinuxContainer
    let config: BootConfig
    let directory: URL

    func run(_ arguments: [String], mode: Execution) async throws -> Int32 {
        let (input, stdin) = AsyncStream<Data>.makeStream()

        let proc = try await container.exec(UUID().uuidString) { [config, directory] process in
            process.arguments = arguments
            process.workingDirectory = config.directory
            process.environmentVariables = config.environment
            process.user = .init(username: config.user)

            if case .attached(let io, let inputMode) = mode {
                process.terminal = inputMode == .terminal
                process.stdout = Relay(channel: io, error: false)
                if !process.terminal {
                    process.stderr = Relay(channel: io, error: true)
                }
                if inputMode != .none {
                    process.stdin = InputStreamAdapter(input: input)
                }
            } else {
                process.stdout = try AppendLog(directory.appendingPathComponent("stdout.log"))
                process.stderr = try AppendLog(directory.appendingPathComponent("stderr.log"))
            }
        }

        do {
            try await proc.start()
        } catch {
            try? await proc.delete()
            throw error
        }

        guard case .attached(let io, let inputMode) = mode else {
            Task {
                _ = try? await proc.wait()
                try? await proc.delete()
            }
            return 0
        }


        let reader = Task {
            await io.consume { event in
                switch event {
                case .resize(let columns, let rows) where inputMode == .terminal:
                    try? await proc.resize(to: .init(width: columns, height: rows))

                case .bytes(let data) where inputMode != .none: stdin.yield(data)
                case .eof: stdin.finish()

                case .disconnected:
                    stdin.finish()
                    try? await proc.kill(.kill)
                    return

                default: break
                }
            }
        }

        defer {
            reader.cancel()
            stdin.finish()
        }

        do {
            let code = try await proc.wait().exitCode
            try await proc.delete()
            return code
        } catch {
            try? await proc.delete()
            throw error
        }
    }
}


private struct InputStreamAdapter: ReaderStream {
    let input: AsyncStream<Data>

    func stream() -> AsyncStream<Data> { input }
}

private struct Relay: Writer {
    let channel: SessionIO
    let error: Bool

    func write(_ data: Data) throws { try channel.write(data, error) }
    func close() throws {}
}
