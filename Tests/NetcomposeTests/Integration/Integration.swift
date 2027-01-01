import Containerization
import CryptoKit
import Darwin
import Domain
import Foundation
import ServiceManager
import Session
import Synchronization
import Testing

@testable import NetcomposeDaemon

@Suite(.serialized, .enabled(if: Sandbox.binaries != nil))
struct Integration {
    @Suite struct Core {}
    @Suite struct Registry {}
    @Suite struct BuildKit {}
    @Suite struct LaunchAgent {}
    @Suite struct Internet {}
}


/// A test owns the daemon it starts. All commands run against the same private store.
final class Sandbox {
    static let alpine = "docker.io/library/alpine:3.22"
    #if VMIntegration
        static let binaries = ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_BIN"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

    #else
        static let binaries: URL? = nil
    #endif

    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    // Only the immutable kernel is shared. Each daemon verifies its own private copy.
    private static let kernel = Mutex<(name: String, bytes: Data)?>(nil)

    let home = URL(fileURLWithPath: "/private/tmp/netcompose-\(UUID())", isDirectory: true)
    var file: URL { home.appendingPathComponent("compose.yml") }
    var environment: [String: String] = [:]

    private let bin: URL
    private var daemon: Process?
    private var registeredAgent: String?

    init() throws {
        bin = try #require(Self.binaries)
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        environment["NETCOMPOSE_HOME"] = home.path
        if let kernel = Self.kernel.withLock({ $0 }) {
            try kernel.bytes.write(to: home.appendingPathComponent(kernel.name), options: .withoutOverwriting)
        } else if let path = ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_KERNEL"], !path.isEmpty {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try #require(digest == KernelRelease.arm64.kernelDigest)
            try bytes.write(
                to: home.appendingPathComponent("vmlinux-arm64-" + digest),
                options: .withoutOverwriting
            )
        }
    }

    deinit {
        do {
            try stop()
            if registeredAgent != nil { try unregisterAgent() }
            try withExclusiveHome {
                try ServiceManager(home: home).stopNetwork()
                try FileManager.default.removeItem(at: home)
            }
        } catch {
            Issue.record("Cannot safely remove \(home.path): \(error)")
        }
    }


    func alpineArchive() async throws -> URL {
        if let path = ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_OCI"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }

        let store = try ImageStore(path: home.appendingPathComponent("fixture-store"))
        let layout = home.appendingPathComponent("alpine")
        _ = try await store.pull(reference: Self.alpine, platform: .current)
        try await store.save(references: [Self.alpine], out: layout, platform: .current)
        return layout
    }

    func start(_ archive: URL? = nil, offline: Bool = false) throws {
        let arguments = archive.map { ["--oci", $0.path] } ?? []
        let process: Process
        if offline {
            let profile = #"(version 1)(allow default)(deny network-outbound (remote ip "*:*"))"#
            process = command(
                "/usr/bin/sandbox-exec",
                ["-p", profile, bin.appendingPathComponent("netcomposed").path] + arguments
            )
        } else {
            process = command("netcomposed", arguments)
        }
        try process.run()
        daemon = process
        try waitReady()
        try Self.kernel.withLock { cache in
            guard cache == nil else { return }
            let files = try FileManager.default.contentsOfDirectory(atPath: home.path)
            if let name = files.first(where: { $0.hasPrefix("vmlinux-arm64-") }) {
                cache = (name, try Data(contentsOf: home.appendingPathComponent(name)))
            }
        }
    }

    /// API readiness and VM publication are separate. Wait only for the
    /// named services, without replaying an exec or any mutating command.
    func waitForRunning(_ names: String...) throws {
        try eventually(timeout: 30) {
            let rows = try cli("ps").split(separator: "\n")
            let published = rows.compactMap { row -> String? in
                let columns = row.split(separator: "\t")
                guard columns.count >= 2, columns[1] == "running" else { return nil }
                return String(columns[0])
            }
            return Set(names).isSubset(of: published)
        }
    }

    private func waitReady() throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 120
        while true {
            if daemon?.isRunning == false { throw Problem("netcomposed exited during startup") }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Problem("Timed out waiting for netcomposed") }

            if FileManager.default.fileExists(atPath: home.path + "/daemon.sock") {
                let probe = command("netcompose", ["-p", "ready", "ps"])
                probe.standardOutput = FileHandle.nullDevice
                probe.standardError = FileHandle.nullDevice
                try probe.run()
                try waitForExit(probe, timeout: min(remaining, 5))
                if probe.terminationStatus == 0 { return }
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    func stop(crash: Bool = false) throws {
        guard let daemon else { return }
        defer { self.daemon = nil }

        if crash { kill(daemon.processIdentifier, SIGKILL) } else { daemon.terminate() }
        try waitForExit(daemon, timeout: 30)
        if !crash { try #require(daemon.terminationStatus == 0) }
    }


    func registerAgent(_ plist: URL, domain: String, label: String) throws {
        try run("/bin/launchctl", ["bootstrap", domain, plist.path])
        registeredAgent = "\(domain)/\(label)"
        try waitReady()
    }

    func unregisterAgent() throws {
        guard let registeredAgent else { return }
        try run("/bin/launchctl", ["bootout", registeredAgent])
        self.registeredAgent = nil
        try withExclusiveHome {}
    }

    private func withExclusiveHome(_ body: () throws -> Void) throws {
        let fd = open(home.path + "/daemon.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("Unable to open daemon lock") }
        defer { close(fd) }

        try eventually(timeout: 30) {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            guard errno == EWOULDBLOCK else { throw Problem("Unable to lock daemon home") }
            return false
        }
        try body()
    }


    func command(_ name: String, _ arguments: [String]) -> Process {
        let process = Process()
        process.currentDirectoryURL = home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.executableURL =
            name.hasPrefix("/") ? URL(fileURLWithPath: name) : bin.appendingPathComponent(name)
        process.arguments = arguments
        return process
    }

    @discardableResult
    func cli(_ arguments: String...) throws -> String {
        try run("netcompose", arguments).text
    }

    @discardableResult
    func reject(_ arguments: String...) throws -> String {
        let result = try capture(arguments)
        try #require(result.code != 0, "Unexpected success: \(arguments)")
        return result.diagnostic
    }

    struct Output {
        let code: Int32
        let data: Data
        let diagnostic: String
        var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines) }
    }

    @discardableResult
    func run(_ name: String, _ arguments: [String]) throws -> Output {
        let result = try capture(arguments, executable: name)
        guard result.code == 0 else { throw Problem("\(name) \(arguments): \(result.diagnostic)") }
        return result
    }

    // Files avoid pipe backpressure when testing simultaneous binary stdin and stdout.
    func capture(
        _ arguments: [String],
        executable: String = "netcompose",
        input: Data = Data(),
        pipe: Bool = false
    ) throws -> Output {
        let dir = home.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stdin = dir.appendingPathComponent("stdin")
        let stdout = dir.appendingPathComponent("stdout")
        let stderr = dir.appendingPathComponent("stderr")
        try Data().write(to: stdout)
        try Data().write(to: stderr)

        let process = command(executable, arguments)
        let stream = pipe ? Pipe() : nil
        if let stream {
            process.standardInput = stream
        } else if !input.isEmpty {
            try input.write(to: stdin)
            process.standardInput = try FileHandle(forReadingFrom: stdin)
        }
        process.standardOutput = try FileHandle(forWritingTo: stdout)
        process.standardError = try FileHandle(forWritingTo: stderr)
        try process.run()
        try waitForExit(process, timeout: 180, stdin: stream?.fileHandleForWriting, input: input)

        return try Output(
            code: process.terminationStatus,
            data: Data(contentsOf: stdout),
            diagnostic: String(contentsOf: stderr, encoding: .utf8)
        )
    }
}


func eventually(timeout: TimeInterval = 10, _ condition: () throws -> Bool) throws {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    while try !condition() {
        guard ProcessInfo.processInfo.systemUptime < end else { throw Problem("Timed out after \(timeout)s") }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

func waitForExit(
    _ process: Process,
    timeout: TimeInterval = 10,
    stdin: FileHandle? = nil,
    input: Data = Data()
) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    do {
        if let stdin {
            try send(input, to: stdin, deadline: deadline)
            try stdin.close()
        }
        try eventually(timeout: deadline - ProcessInfo.processInfo.systemUptime) { !process.isRunning }
    } catch {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        throw error
    }
}


private func send(_ input: Data, to handle: FileHandle, deadline: TimeInterval) throws {
    let fd = handle.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
        throw Problem("Cannot configure stdin pipe")
    }
    var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    try input.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Problem("Timed out writing stdin") }
            let result = poll(&ready, 1, Int32(remaining * 1000))
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw Problem("Cannot poll stdin") }
            if result == 0 { throw Problem("Timed out writing stdin") }

            let written = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if written < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard written > 0 else { throw Problem("Cannot write stdin") }
            offset += written
        }
    }
}
