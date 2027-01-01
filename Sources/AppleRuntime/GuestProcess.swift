import Containerization
import Domain
import Foundation
import Lifecycle
import Session

struct GuestProcess {
    let container: LinuxContainer
    let config: BootConfig
    let directory: LaunchDirectory

    func run(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) async throws -> Int32 {
        try mode.checkConnection()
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
                    process.stdin = InputStreamAdapter(channel: io)
                }
            } else {
                let directory = try directory.verified()
                process.stdout = try AppendLog(directory.appendingPathComponent("stdout.log"))
                process.stderr = try AppendLog(directory.appendingPathComponent("stderr.log"))
            }
        }

        do {
            try mode.checkConnection()
            try permit.begin()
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


        let code: Int32
        do {
            code = try await waitForExit(of: proc, io: io, inputMode: inputMode)
        } catch {
            try? await proc.delete()
            throw error
        }

        try await proc.delete()
        return code
    }


    private func waitForExit(
        of proc: LinuxProcess,
        io: SessionIO,
        inputMode: Execution.Input
    ) async throws -> Int32 {
        let group = await ExecGroup.capture(proc, in: container)
        let reader = Task {
            await io.consumeControl { event in
                switch event {
                case .resize(let columns, let rows) where inputMode == .terminal:
                    try? await proc.resize(to: .init(width: columns, height: rows))

                case .disconnected:
                    await group.terminate(proc)

                default: break
                }
            }
        }

        let result: Result<Int32, Error>
        do {
            result = .success(try await proc.wait().exitCode)
        } catch {
            result = .failure(error)
        }

        // Let an in-flight disconnect finish signalling before deleting the exec.
        if !io.disconnected { reader.cancel() }
        await reader.value
        await group.close()

        return try result.get()
    }
}


extension Execution {
    fileprivate func checkConnection() throws {
        try Task.checkCancellation()
        if case .attached(let io, _) = self, io.disconnected { throw CancellationError() }
    }
}


/// vmexec calls setsid() before executing the command. Its guest PID is also
/// the process group ID, distinct from the PID visible inside the container.
struct ExecGroupID: Sendable {
    let leader: Int32
    let inode: UInt64

    init?(leader: Int32, inode: UInt64) {
        guard leader > 1, inode != 0 else { return nil }
        self.leader = leader
        self.inode = inode
    }

    func signalTarget(currentInode: UInt64) -> Int32? {
        guard currentInode == inode else { return nil }
        return -leader
    }
}


private enum ExecGroup: Sendable {
    case single
    case managed(Vminitd, ExecGroupID)

    static func capture(_ process: LinuxProcess, in container: LinuxContainer) async -> Self {
        let pid = process.pid
        guard pid > 1, container.config.ociRuntimePath == nil else { return .single }
        do {
            return try await container.withVirtualMachineInstance { vm in
                let agent = try await vm.dialAgent()
                if let linux = agent as? Vminitd,
                    let info = try? await linux.stat(root: "/proc", path: String(pid)),
                    let group = ExecGroupID(leader: pid, inode: info.ino)
                {
                    return .managed(linux, group)
                }
                try? await agent.close()
                return .single
            }
        } catch {
            return .single
        }
    }

    func terminate(_ process: LinuxProcess) async {
        if case .managed(let agent, let group) = self {
            do {
                try await process.kill(.Linux.stop)
                let info = try await agent.stat(root: "/proc", path: String(group.leader))
                if let target = group.signalTarget(currentInode: info.ino),
                    try await agent.kill(pid: target, signal: Signal.kill.rawValue) == 0
                {
                    return
                }
            } catch {
                // The leader may have exited while the disconnect was in flight.
            }
        }
        try? await process.kill(.kill)
    }

    func close() async {
        if case .managed(let agent, _) = self { try? await agent.close() }
    }
}


private struct InputStreamAdapter: ReaderStream {
    let channel: SessionIO

    func stream() -> AsyncStream<Data> { channel.standardInput() }
}

private struct Relay: Writer {
    let channel: SessionIO
    let error: Bool

    func write(_ data: Data) throws { try channel.write(data, error) }
    func close() throws {}
}
