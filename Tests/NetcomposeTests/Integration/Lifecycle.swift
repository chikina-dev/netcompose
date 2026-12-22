import Foundation
import Testing

extension Integration {
    @Test func diskAndRestartPolicy() throws {
        let vm = try Sandbox()
        try vm.start(vm.alpineArchive())

        func create() throws {
            try vm.cli(
                "up",
                "-d",
                "--network",
                "none",
                "--restart",
                "unless-stopped",
                "app",
                Self.alpine,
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


    @Test func failedJobRetriesOnce() throws {
        let vm = try Sandbox()
        try vm.start(vm.alpineArchive())
        try vm.cli(
            "up",
            "-d",
            "--network",
            "none",
            "--restart",
            "on-failure:1",
            "job",
            Self.alpine,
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
    }


    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETCOMPOSE_TEST_LAUNCHD"] == "1"))
    func launchAgentRestoresAlwaysService() throws {
        let vm = try Sandbox()
        try vm.start(vm.alpineArchive())
        try vm.cli(
            "up",
            "-d",
            "--network",
            "none",
            "--restart",
            "always",
            "app",
            Self.alpine,
            "sleep",
            "3600"
        )
        try vm.cli("exec", "app", "sh", "-ec", "echo saved >/marker")
        try vm.cli("stop", "app")
        try vm.stop()

        let domain = "gui/\(getuid())"
        let label = "local.netcompose.test.\(UUID())"
        let plist = vm.home.appendingPathComponent(label + ".plist")
        vm.environment["NETCOMPOSE_LABEL"] = label
        try vm.run("netcomposed", ["--print-launch-agent"]).data.write(to: plist)

        try vm.run("launchctl", ["bootstrap", domain, plist.path])
        defer {
            do {
                try vm.run("launchctl", ["bootout", "\(domain)/\(label)"])
                try eventually { !FileManager.default.fileExists(atPath: vm.home.path + "/daemon.sock") }
            } catch { Issue.record(error) }
        }

        try vm.waitReady()
        #expect(try vm.cli("ps").contains("app\trunning"))
        #expect(try vm.cli("exec", "app", "cat", "/marker") == "saved")
        try vm.cli("down")
    }
}
