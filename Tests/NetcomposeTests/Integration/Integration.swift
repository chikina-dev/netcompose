import Darwin
import Domain
import Foundation
import LocalAPI
import Testing

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["NETCOMPOSE_INTEGRATION"] == "1"))
struct Integration {
    static let alpine = "docker.io/library/alpine:3.22"
}


/// A test owns the daemon it starts. All commands run against the same private store.
final class Sandbox {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    let home = URL(fileURLWithPath: "/private/tmp/netcompose-\(UUID())", isDirectory: true)
    var file: URL { home.appendingPathComponent("compose.yml") }
    var environment = ProcessInfo.processInfo.environment

    private let bin: URL
    private var daemon: Process?

    init() throws {
        let path = environment["BIN_DIR"] ?? ".build/debug"
        bin = URL(fileURLWithPath: path, isDirectory: true, relativeTo: Self.root).standardizedFileURL
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        environment["NETCOMPOSE_HOME"] = home.path
        for key in ["COMPOSE_PROJECT_NAME", "COMPOSE_FILE", "MESSAGE", "VERSION", "NETCOMPOSE_DAEMON"] {
            environment[key] = nil
        }
    }

    deinit {
        try? stop()
        try? FileManager.default.removeItem(at: home)
    }


    func alpineArchive() throws -> URL {
        if let path = environment["NETCOMPOSE_TEST_OCI"] { return URL(fileURLWithPath: path) }

        let archive = home.appendingPathComponent("alpine.tar")
        try run(
            "container",
            ["image", "save", "--platform", "linux/arm64", "--output", archive.path, "alpine:3.22"]
        )
        return archive
    }

    func start(_ archive: URL? = nil) throws {
        let arguments = archive.map { ["--oci", $0.path] } ?? []
        let process = command("netcomposed", arguments)
        try process.run()
        daemon = process
        try waitReady()
    }

    func waitReady() throws {
        let request = Request(project: "ready", service: "", command: .status)
        try eventually(timeout: 30) {
            if self.daemon?.isRunning == false { throw Problem("netcomposed exited during startup") }
            return (try? Transport.call(request, home: self.home))?.code == 0
        }
    }

    func stop(crash: Bool = false) throws {
        guard let daemon else { return }
        defer { self.daemon = nil }

        if crash { kill(daemon.processIdentifier, SIGKILL) } else { daemon.terminate() }
        try waitForExit(daemon, timeout: 30)
        if !crash { try #require(daemon.terminationStatus == 0) }
    }


    func command(_ name: String, _ arguments: [String]) -> Process {
        let process = Process()
        process.currentDirectoryURL = home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.executableURL =
            name.hasPrefix("netcompose")
            ? bin.appendingPathComponent(name) : URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = name.hasPrefix("netcompose") ? arguments : [name] + arguments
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
        if let stream {
            try stream.fileHandleForWriting.write(contentsOf: input)
            try stream.fileHandleForWriting.close()
        }
        try waitForExit(process, timeout: 180)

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

func waitForExit(_ process: Process, timeout: TimeInterval = 10) throws {
    do {
        try eventually(timeout: timeout) { !process.isRunning }
    } catch {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        throw error
    }
}
