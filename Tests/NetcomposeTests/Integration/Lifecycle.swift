import Foundation
import NetworkIPC
import ServiceManager
import Testing

@testable import Persistence

extension Integration.Core {
    @Test func completedStopRestoresOnlyAlwaysAcrossDaemonRestart() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: restartpolicies
        services:
          automatic:
            image: alpine:3.22
            command: [sh, -ec, "printf x >>/boots; sync; exec sleep 300"]
            network_mode: none
            restart: always
          manual:
            image: alpine:3.22
            command: [sh, -ec, "printf x >>/boots; sync; exec sleep 300"]
            network_mode: none
            restart: unless-stopped
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        func requireBoots(_ expected: String, for name: String) throws {
            let boots = try vm.cli(
                "exec",
                name,
                "sh",
                "-ec",
                "for i in 1 2 3 4 5; do test -s /boots && break; sleep 1; done; cat /boots"
            )
            try #require(boots == expected)
        }

        try vm.cli("up", "-d")
        try vm.cli("up", "-d")
        try requireBoots("x", for: "automatic")
        try requireBoots("x", for: "manual")
        try vm.cli("stop")
        let stopped = try vm.cli("ps")
        #expect(stopped.contains("automatic\tstopped"))
        #expect(stopped.contains("manual\tstopped"))

        try vm.stop(crash: true)
        try vm.start()
        try vm.waitForRunning("automatic")
        let restored = try vm.cli("ps")
        #expect(restored.contains("automatic\trunning"))
        #expect(restored.contains("manual\tstopped"))
        try vm.cli("start", "manual")
        #expect(try vm.cli("exec", "manual", "echo", "ok") == "ok")
        try requireBoots("xx", for: "automatic")
        try requireBoots("xx", for: "manual")
        try vm.cli("down")
    }

    @Test func migrationKeepsStoppedGuestDiskAcrossColdStart() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try vm.cli("-p", "seed", "up", "-d", "--network", "none", "app", Sandbox.alpine, "sleep", "300")
        try vm.cli("-p", "seed", "exec", "app", "sh", "-ec", "echo original >/marker; sync")
        try vm.cli("-p", "seed", "stop")
        try vm.stop()

        let seed = try ContainerFiles(home: vm.home, project: "seed", service: "app")
        let record = try #require(try seed.load())
        let migrated = try ContainerFiles(home: vm.home, project: "legacy", service: "app")
        let legacy = migrated.parent.appendingPathComponent("app")
        let manager = FileManager.default
        try manager.createDirectory(at: legacy, withIntermediateDirectories: true)
        let config: [String: Any] = [
            "version": 2, "project": "legacy", "service": "app", "manuallyStopped": true,
            "boot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(record.boot)),
        ]
        try JSONSerialization.data(withJSONObject: config).write(
            to: legacy.appendingPathComponent("config.json")
        )
        try manager.copyItem(
            at: seed.directory.appendingPathComponent("rootfs.ext4"),
            to: legacy.appendingPathComponent("rootfs.ext4")
        )
        for leaf in ["stdout.log", "stderr.log", "notes"] {
            try Data(leaf.utf8).write(to: legacy.appendingPathComponent(leaf))
        }

        try vm.start()
        try #require(try vm.cli("-p", "legacy", "ps").contains("app\tstopped"))
        let owner = try #require(try migrated.load())
        #expect(owner.id != record.id)
        #expect(try manager.contentsOfDirectory(atPath: legacy.path) == ["notes"])
        for leaf in ["stdout.log", "stderr.log"] {
            #expect(try Data(contentsOf: migrated.directory.appendingPathComponent(leaf)) == Data(leaf.utf8))
        }

        try vm.stop(crash: true)
        try vm.start()
        #expect(try migrated.load() == owner)
        try vm.cli("-p", "legacy", "start", "app")
        #expect(try vm.cli("-p", "legacy", "exec", "app", "cat", "/marker") == "original")
        try vm.cli("-p", "legacy", "down")
        #expect(try seed.load() == record)
        try vm.cli("-p", "seed", "down")
    }


    @Test func diskAndRestartPolicy() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())

        func create() throws {
            try vm.cli(
                "up",
                "-d",
                "--network",
                "none",
                "--restart",
                "unless-stopped",
                "app",
                Sandbox.alpine,
                "sleep",
                "3600"
            )
        }

        try create()
        try vm.cli("exec", "app", "sh", "-ec", "echo saved >/marker")
        try vm.cli("stop", "app")
        try vm.cli("start", "app")
        #expect(try vm.cli("exec", "app", "cat", "/marker") == "saved")

        for crash in [false, true] {
            try vm.cli("exec", "app", "sync")
            try vm.stop(crash: crash)
            try vm.start()
            try vm.waitForRunning("app")
            #expect(try vm.cli("exec", "app", "cat", "/marker") == "saved")
        }

        try vm.cli("stop", "app")
        try vm.stop()
        try vm.start()
        #expect(try vm.cli("ps").contains("app\tstopped"))
        try vm.cli("start", "app")
        #expect(try vm.cli("exec", "app", "cat", "/marker") == "saved")

        try vm.cli("down")
        try create()
        try vm.cli("exec", "app", "sh", "-ec", "test ! -e /marker")
        try vm.cli("down")
        try vm.cli("down")
    }


    @Test func failedJobRetriesOnce() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try vm.cli(
            "up",
            "-d",
            "--network",
            "none",
            "--restart",
            "on-failure:1",
            "job",
            Sandbox.alpine,
            "sh",
            "-c",
            "echo attempt; echo diagnostic >&2; exit 7"
        )

        try eventually(timeout: 30) {
            try vm.cli("ps").contains("job\texited\t7") && vm.cli("logs", "job") == "attempt\nattempt"
        }
        let logs = try vm.run("netcompose", ["logs", "job"])
        #expect(logs.diagnostic == "diagnostic\ndiagnostic\n")
        try vm.cli("down")

        try """
        name: foreground
        services:
          job:
            image: alpine:3.22
            pull_policy: never
            command: [sh, -c, "echo attempt; exit 1"]
            restart: on-failure:3
            network_mode: none
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        let output = try vm.cli("up")
        #expect(output.split(separator: "\n").filter { $0 == "attempt" }.count == 4)
        try vm.cli("down")
    }
}


extension Integration.LaunchAgent {
    @Test func networkOutageProtectsRunningGuestsAndAllowsLocalWork() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: mixed
        services:
          online:
            image: alpine:3.22
            command: [sleep, "300"]
            networks: [lan]
          local:
            image: alpine:3.22
            network_mode: none
            command: [sleep, "300"]
        networks:
          lan: {internal: true}
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")
        try vm.cli("stop", "local")
        let boot = try vm.cli("exec", "online", "cat", "/proc/sys/kernel/random/boot_id")

        try ServiceManager(home: vm.home).stopNetwork()
        try vm.reject("restart", "online")
        try vm.reject("down", "online")
        #expect(try vm.cli("exec", "online", "cat", "/proc/sys/kernel/random/boot_id") == boot)
        try vm.cli("start", "local")
        #expect(try vm.cli("exec", "local", "echo", "ok") == "ok")
        let stopped = try vm.capture(["stop"])
        #expect(stopped.code == 2)
        #expect(stopped.diagnostic.contains("Network cleanup pending"))
        let status = try vm.cli("ps")
        #expect(status.contains("online\tstopped"))
        #expect(status.contains("local\tstopped"))

        let label = Endpoint(home: vm.home).service
        let plist = vm.home.appendingPathComponent(label + ".plist")
        try vm.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path])
        try vm.cli("start", "online")
        #expect(try vm.cli("exec", "online", "echo", "restored") == "restored")
        try vm.cli("down")
    }


    @Test func launchAgentRestoresAlwaysService() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try vm.cli(
            "up",
            "-d",
            "--network",
            "none",
            "--restart",
            "always",
            "app",
            Sandbox.alpine,
            "sleep",
            "3600"
        )
        try vm.cli("exec", "app", "sh", "-ec", "echo saved >/marker")
        try vm.cli("stop", "app")
        try vm.stop()

        let domain = "gui/\(getuid())"
        let label = "local.netcompose.test.\(UUID())"
        let plist = vm.home.appendingPathComponent(label + ".plist")
        let template = try vm.run("netcomposed", ["--print-launch-agent"]).data
        let settings = try PropertyListSerialization.propertyList(from: template, format: nil)
        var agent = try #require(settings as? [String: Any])
        #expect((agent["Label"] as? String)?.hasSuffix(".daemon") == true)
        agent["Label"] = label
        try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0).write(to: plist)

        try vm.registerAgent(plist, domain: domain, label: label)
        defer {
            do { try vm.unregisterAgent() } catch { Issue.record(error) }
        }

        #expect(try vm.cli("ps").contains("app\trunning"))
        #expect(try vm.cli("exec", "app", "cat", "/marker") == "saved")
        try vm.cli("down")
    }
}
