import Darwin
import Foundation
import NetworkIPC
import Testing

@testable import Persistence

extension Integration.Core {
    @Test func coldStartRestoresOnlyVerifiedNetworkOwners() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: partition
        services:
          worker:
            image: alpine:3.22
            restart: always
            command: [sleep, "300"]
            networks: [lan]
          damaged:
            image: alpine:3.22
            restart: always
            command: [sleep, "300"]
            network_mode: none
        networks:
          lan: {internal: true}
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        try vm.cli("up", "-d")
        let original = try vm.cli("exec", "worker", "cat", "/proc/sys/kernel/random/boot_id")
        try vm.stop(crash: true)
        let files = try ContainerFiles(home: vm.home, project: "partition", service: "damaged")
        let config = try files.directory.appendingPathComponent("config.json")
        let saved = try Data(contentsOf: config)
        try Data().write(to: config)

        try vm.start()
        try vm.waitForRunning("worker")
        let restored = try vm.cli("exec", "worker", "cat", "/proc/sys/kernel/random/boot_id")
        try #require(original != restored)
        try #require(try vm.cli("exec", "worker", "ip", "-4", "addr", "show", "eth0").contains("inet "))
        try vm.reject("exec", "damaged", "true")

        try saved.write(to: config)
        try vm.cli("up", "-d", "damaged")
        #expect(try vm.cli("exec", "worker", "cat", "/proc/sys/kernel/random/boot_id") == restored)
        try vm.cli("exec", "damaged", "true")
        try vm.cli("down")
    }


    @Test func hostsConvergeAfterNetworkOutageDuringDetach() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: hosts
        services:
          client:
            image: alpine:3.22
            command: [sleep, "300"]
            networks: [lan]
          server:
            image: alpine:3.22
            command: [sleep, "300"]
            networks: [lan]
        networks:
          lan: {internal: true}
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")
        let boot = try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id")
        try #require(try vm.cli("exec", "client", "cat", "/etc/hosts").contains(" server"))
        let job = "gui/\(getuid())/\(Endpoint(home: vm.home).service)"
        try vm.run("/bin/launchctl", ["kill", "SIGSTOP", job])
        do {
            let result = try vm.capture(["stop", "server"])
            try #require(result.code == 2, "\(result.diagnostic)")
        } catch {
            _ = try? vm.run("/bin/launchctl", ["kill", "SIGCONT", job])
            throw error
        }
        try vm.run("/bin/launchctl", ["kill", "SIGCONT", job])
        try eventually(timeout: 65) { try !vm.cli("exec", "client", "cat", "/etc/hosts").contains(" server") }
        try #require(try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id") == boot)
        try vm.cli("down")
    }

    @Test func networkServiceDeathAndBlockedRecovery() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: interruption
        services:
          worker:
            image: alpine:3.22
            command: [sleep, "600"]
            restart: unless-stopped
            networks: [lan]
          peer:
            image: alpine:3.22
            command: [sleep, "600"]
            restart: unless-stopped
            networks: [lan]
        networks:
          lan:
            internal: true
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")

        let job = "gui/\(getuid())/\(Endpoint(home: vm.home).service)"
        func signalNetwork(_ signal: String) throws {
            try vm.run("/bin/launchctl", ["kill", signal, job])
        }
        func checkNetwork() throws -> String {
            let address = try vm.cli("exec", "worker", "ip", "-4", "addr", "show", "eth0")
            try #require(address.contains("inet "))
            try vm.cli("exec", "peer", "ping", "-c", "1", "-W", "2", "worker")
            return try vm.cli("exec", "worker", "cat", "/proc/sys/kernel/random/boot_id")
        }

        let original = try checkNetwork()
        try signalNetwork("SIGSTOP")
        do {
            let status = try vm.cli("system", "status")
            try #require(status.contains("Network request timed out"), "\(status)")
            try crashDuringRecovery(vm)
        } catch {
            try? signalNetwork("SIGCONT")
            throw error
        }
        try signalNetwork("SIGCONT")
        try vm.start()
        try vm.waitForRunning("worker", "peer")
        let recovered = try checkNetwork()
        #expect(recovered != original)
        try vm.cli("system", "status")
        #expect(try checkNetwork() == recovered)

        let healthy = try vm.cli("system", "status")
        try signalNetwork("SIGKILL")
        let blocked = try vm.cli("system", "status")
        try #require(blocked.contains("unavailable") || blocked.contains("unverified"), "\(blocked)")
        try #require(try vm.cli("exec", "worker", "cat", "/proc/sys/kernel/random/boot_id") == recovered)

        let stopped = try vm.capture(["stop"])
        #expect(stopped.code == 2)
        try vm.cli("start")
        let reconnected = try checkNetwork()
        #expect(reconnected != recovered)
        #expect(try vm.cli("system", "status") != healthy)
        try vm.cli("system", "status")
        #expect(try checkNetwork() == reconnected)
        try vm.cli("down")
    }

    private func crashDuringRecovery(_ vm: Sandbox) throws {
        // Either client may win admission. The other must be rejected while networkd is suspended.
        let contenders = (0..<2).map { _ in vm.command("netcompose", ["restart", "worker"]) }
        let diagnostics = [Pipe(), Pipe()]
        defer { for task in contenders where task.isRunning { task.terminate() } }
        for (task, error) in zip(contenders, diagnostics) {
            task.standardOutput = FileHandle.nullDevice
            task.standardError = error
            try task.run()
        }

        try eventually(timeout: 8) { contenders.contains { !$0.isRunning } }
        let rejected = try #require(contenders.firstIndex { !$0.isRunning })
        let data = diagnostics[rejected].fileHandleForReading.readDataToEndOfFile()
        let reason = String(decoding: data, as: UTF8.self)
        try #require(reason.contains("Conflicting"), "\(reason)")

        let pending = contenders[1 - rejected]
        try #require(pending.isRunning)
        try vm.stop(crash: true)
        try waitForExit(pending)
        #expect(pending.terminationStatus != 0)
    }
}
