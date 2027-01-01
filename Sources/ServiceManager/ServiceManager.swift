import Domain
import Foundation
import LocalAPI
import NetworkIPC

/// Hold manager ownership across stop and bootstrap. After the old daemon
/// exits, keep its socket owner slot until network cleanup and receipt read
/// have both finished. No lock is inherited by launchctl.
struct ServiceTransition {
    private let home: URL
    private let manager: HomeLock

    init(home: URL) throws {
        guard let manager = try HomeLock(.manager, in: home) else {
            throw Problem("Another system operation is in progress")
        }
        self.manager = manager
        self.home = home
    }

    func finishShutdown(until deadline: ContinuousClock.Instant, _ finish: (HomeLock) throws -> Void) throws {
        while true {
            if let owner = try HomeLock(.daemon, in: home) {
                return try withExtendedLifetime(owner) { try finish(owner) }
            }
            guard ContinuousClock.now < deadline else { throw Problem("Daemon shutdown unconfirmed") }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}


package struct ServiceManager {
    private let home: URL
    private let endpoint: Endpoint
    private let bin: URL
    private var domain: String { "gui/\(getuid())" }

    package init(home: URL) {
        endpoint = Endpoint(home: home)
        self.home = URL(fileURLWithPath: endpoint.home, isDirectory: true)
        bin = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent()
    }

    package enum Action: String { case start, stop, restart, status }

    private var daemon: String { endpoint.label + ".daemon" }

    private var brew: String? {
        let standard = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/netcompose"
        )
        return Endpoint(home: standard).home == endpoint.home ? "homebrew.mxcl.netcompose" : nil
    }

    package static func build() throws -> String {
        try ["netcompose", "netcomposed", "netcompose-networkd"].map(Endpoint.requirement).joined(
            separator: "/"
        )
    }

    private struct BuildMismatch: Error, CustomStringConvertible {
        let description = "Incompatible build. Run netcompose system restart."
    }

    private func health() throws -> String {
        var request = Request(project: "", service: "", command: .health)
        request.build = try Self.build()
        let reply = try Transport.call(request, home: home)
        if reply.code != 0, reply.stderr.hasPrefix("Incompatible build.") { throw BuildMismatch() }
        guard reply.code == 0 else { throw Problem(reply.stderr) }
        return reply.stdout
    }

    package func run(_ action: Action) throws -> String {
        if action == .status {
            if try !running() { return "netcomposed stopped" }
            return try health()
        }
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw Problem("Expected private home (0700)") }

        let transition = try ServiceTransition(home: home)
        return try withExtendedLifetime(transition) {
            try change(action, under: transition)
        }
    }

    private func change(_ action: Action, under transition: ServiceTransition) throws -> String {
        if action == .stop || action == .restart {
            try stop(transition, requireReceipt: action == .stop)
            if action == .stop { return "netcomposed stopped" }
        }

        if try running() {
            do { return try health() } catch is BuildMismatch { try stop(transition) }
        }
        try bootstrap(daemonSettings, label: daemon)

        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            if let result = try? health() { return result }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw Problem("Daemon did not become ready. Check \(home.path)/daemon.log")
    }

    private func running() throws -> Bool {
        let fd = open(home.appendingPathComponent("daemon.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return false }
        guard fd >= 0 else { throw Problem("Cannot inspect daemon lock") }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw Problem("Cannot inspect daemon lock") }
        return true
    }

    private func stop(_ transition: ServiceTransition, requireReceipt: Bool = false) throws {
        let wasRunning = try running()
        var managed = false
        for label in [daemon, brew].compactMap({ $0 }) where try loaded(label) {
            try remove(label)
            managed = true
        }
        if !managed, try running() { throw Problem("Stop the foreground netcomposed process first") }
        try transition.finishShutdown(until: .now + .seconds(45)) { owner in
            try stopNetwork()
            guard requireReceipt && wasRunning else { return }
            switch try owner.receipt() {
            case "stopped": break
            case "pending":
                throw Problem("Daemon stopped with pending cleanup. Start it and check system status.")
            default:
                throw Problem("Daemon exited without confirming shutdown. Check system status after startup.")
            }
        }
    }

    private func remove(_ label: String) throws {
        guard try launchctl(["bootout", domain + "/" + label]) == 0 || !loaded(label) else {
            throw Problem("Cannot stop \(label)")
        }
    }

    package var daemonSettings: [String: Any] {
        [
            "Label": daemon,
            "ProgramArguments": [bin.appendingPathComponent("netcomposed").path],
            "EnvironmentVariables": ["NETCOMPOSE_HOME": home.path],
            "RunAtLoad": true, "KeepAlive": true, "ExitTimeOut": 30,
            "StandardErrorPath": home.appendingPathComponent("daemon.log").path,
        ]
    }

    package func stopNetwork() throws {
        if try loaded(endpoint.service) { try remove(endpoint.service) }
    }

    package func ensureNetwork() throws {
        let build = try Self.build()
        if try loaded(endpoint.service) {
            let url = home.appendingPathComponent(endpoint.service + ".plist")
            if let data = try? Data(contentsOf: url),
                let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
                    as? [String: Any], info["NetcomposeBuild"] as? String == build
            {
                return
            }
            try stopNetwork()
        }
        try bootstrap(
            [
                "Label": endpoint.service,
                "NetcomposeBuild": build,
                "MachServices": [endpoint.service: true],
                "ProgramArguments": [bin.appendingPathComponent("netcompose-networkd").path, home.path],
                "StandardErrorPath": home.appendingPathComponent("network.log").path,
            ],
            label: endpoint.service
        )
    }

    private func bootstrap(_ settings: [String: Any], label: String) throws {
        let path = home.appendingPathComponent(label + ".plist")
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            .write(to: path, options: .atomic)
        guard try launchctl(["bootstrap", domain, path.path]) == 0 || loaded(label) else {
            throw Problem("Cannot start \(label)")
        }
    }

    private func loaded(_ label: String) throws -> Bool {
        try launchctl(["print", domain + "/" + label]) == 0
    }

    private func launchctl(_ arguments: [String]) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus
    }
}
