import Domain
import Foundation
import Networking
import Orchestrator

private final class FakeSegment: NetworkSegment {
    let subnet: String

    init(_ subnet: String) { self.subnet = subnet }
}


actor FakeRuntime: Runtime {
    nonisolated let networks = NetworkManager { config in
        if config.name == "busy" { throw Problem("Injected network failure") }

        return FakeSegment(config.subnet ?? "192.168.77.0/24")
    }

    private(set) var launches = 0
    private(set) var current: FakeGuest?
    var failLaunch = false

    private var pausedLaunch: CheckedContinuation<Void, Never>?
    private var delayLaunch = false

    func pauseNextLaunch() { delayLaunch = true }
    var isPaused: Bool { pausedLaunch != nil }

    func resumeLaunch() {
        pausedLaunch?.resume()
        pausedLaunch = nil
    }

    func rejectLaunch(_ reject: Bool) { failLaunch = reject }


    func resolve(_ spec: Spec) -> BootConfig {
        BootConfig(spec: spec, digest: "test", arguments: spec.command)
    }

    func unpack(_ config: BootConfig, to disk: URL) throws {
        try Data("clean".utf8).write(to: disk)
    }

    func launch(_ config: BootConfig, directory: URL, links: [BoundLink]) async throws -> any Guest {
        if delayLaunch {
            delayLaunch = false
            await withCheckedContinuation { pausedLaunch = $0 }
        }
        if failLaunch || config.arguments == ["fail-boot"] { throw Problem("Injected start failure") }

        launches += 1
        let vm = FakeGuest(disk: directory.appendingPathComponent("rootfs.ext4"))
        current = vm
        return vm
    }
}


actor FakeGuest: Guest {
    let disk: URL
    var code: Int32?
    var waiter: CheckedContinuation<Int32, Never>?
    var failStop = false

    init(disk: URL) { self.disk = disk }


    func exec(_ arguments: [String]) throws -> Output {
        if arguments.first == "write" { try Data(arguments[1].utf8).write(to: disk) }
        return Output(stdout: try String(contentsOf: disk, encoding: .utf8))
    }

    func execute(_ arguments: [String], mode: Execution) throws -> Int32 {
        let result = try exec(arguments)
        if case .attached(let io, _) = mode { try io.write(Data(result.stdout.utf8), false) }

        return result.code
    }


    func rejectStop(_ reject: Bool) { failStop = reject }

    func stop() throws {
        if failStop { throw Problem("Injected stop failure") }
        exit(0)
    }

    func exit(_ status: Int32) {
        guard code == nil else { return }
        code = status
        waiter?.resume(returning: status)
        waiter = nil
    }

    func wait() async -> Int32 {
        if let code { return code }
        return await withCheckedContinuation { waiter = $0 }
    }
}
