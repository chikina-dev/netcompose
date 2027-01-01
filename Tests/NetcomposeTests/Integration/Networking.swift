import Foundation
import Testing

extension Integration.Core {
    @Test func fullDownRetiresTheLastDynamicDeclaration() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: turnover
        services:
          app:
            image: alpine:3.22
            command: [sleep, "300"]
            networks: [lan]
          worker:
            image: alpine:3.22
            command: [sleep, "300"]
            network_mode: none
        networks:
          lan: {internal: true}
        """.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")
        try vm.cli("down", "app")
        try vm.cli("exec", "worker", "true")
        try vm.cli("down")

        try vm.cli("up", "-d")
        try #require(try vm.cli("exec", "app", "ip", "-4", "addr", "show", "eth0").contains("inet "))
        try vm.cli("down")
    }

    @Test func managementCrashKeepsTheLiveNetwork() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: recover
        services:
          client:
            image: alpine:3.22
            restart: unless-stopped
            command: [sleep, "300"]
            networks: [lan]
          server:
            image: alpine:3.22
            restart: always
            command: [sleep, "300"]
            networks:
              lan: {ipv4_address: 172.29.246.2}
        networks:
          lan:
            internal: true
            ipam: {config: [{subnet: 172.29.246.0/24}]}
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        try vm.cli("up", "-d")
        let before = try vm.cli("system", "status")
        try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server")
        try vm.stop(crash: true)
        try vm.start()
        try vm.waitForRunning("server", "client")
        let after = try vm.cli("system", "status")
        #expect(after == before)
        try checkLink(vm, "server", "eth0", "172.29.246.2")
        try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server")
        try vm.cli("stop", "server")
        #expect(try vm.cli("ps").contains("server\tstopped"))
        try vm.cli("start", "server")
        try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server")
        let original = try vm.cli("exec", "server", "cat", "/proc/sys/kernel/random/boot_id")
        try vm.cli("restart", "server")
        try checkLink(vm, "server", "eth0", "172.29.246.2")
        let replacement = try vm.cli("exec", "server", "cat", "/proc/sys/kernel/random/boot_id")
        #expect(original != replacement)
        try vm.cli("up", "-d")
        #expect(try vm.cli("exec", "server", "cat", "/proc/sys/kernel/random/boot_id") == replacement)
        try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server")

        let client = try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id")
        let parallel = ["server", "client"].map { vm.command("netcompose", ["restart", $0]) }
        for process in parallel { try process.run() }
        for process in parallel {
            try waitForExit(process, timeout: 90)
            try #require(process.terminationStatus == 0)
        }
        #expect(try vm.cli("exec", "server", "cat", "/proc/sys/kernel/random/boot_id") != replacement)
        #expect(try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id") != client)
        try checkLink(vm, "server", "eth0", "172.29.246.2")
        try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server")
        try vm.cli("down")
    }

    @Test func partialProjectRestoresDeclaredAddresses() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try """
        name: reservation
        services:
          dynamic:
            image: alpine:3.22
            command: [sleep, "300"]
            restart: unless-stopped
            networks: [lan]
          fixed:
            image: alpine:3.22
            command: [sleep, "300"]
            networks:
              lan: {ipv4_address: 172.29.242.2}
        networks:
          lan:
            internal: true
            ipam: {config: [{subnet: 172.29.242.0/24}]}
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        try vm.cli("up", "-d", "dynamic")
        try checkLink(vm, "dynamic", "eth0", "172.29.242.3")
        let saved = try String(contentsOf: vm.file, encoding: .utf8)
        try saved.replacingOccurrences(of: "172.29.242.2}", with: "172.29.242.3}")
            .write(to: vm.file, atomically: true, encoding: .utf8)
        #expect(try vm.reject("up", "-d", "dynamic").contains("172.29.242.3"))
        try saved.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.stop()
        try vm.start()
        try vm.waitForRunning("dynamic")
        try checkLink(vm, "dynamic", "eth0", "172.29.242.3")
        try vm.cli("up", "-d", "fixed")
        try checkLink(vm, "fixed", "eth0", "172.29.242.2")

        // After a partial down the reservation must survive without any
        // container configuration or live vmnet handle to reconstruct it from.
        try vm.cli("down", "dynamic", "fixed")
        try vm.stop(crash: true)
        try FileManager.default.removeItem(at: vm.file)
        try vm.start()
        try vm.cli(
            "-p",
            "reservation",
            "up",
            "-d",
            "--network",
            "lan,subnet=172.29.242.0/24,internal",
            "other",
            Sandbox.alpine,
            "sleep",
            "300"
        )
        let address = try vm.cli(
            "-p",
            "reservation",
            "exec",
            "other",
            "ip",
            "-4",
            "addr",
            "show",
            "dev",
            "eth0"
        )
        #expect(address.contains("172.29.242.3/24"))
        try vm.cli("-p", "reservation", "down")
    }


    @Test func partialProjectKeepsAnUnusedSubnetAvailable() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())

        let automatic = """
            name: subnets
            services:
              auto:
                image: alpine:3.22
                command: [sleep, "300"]
                restart: unless-stopped
                networks: [automatic]
            """
        try (automatic + "\nnetworks: {automatic: {internal: true}}\n")
            .write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")
        let initial = try vm.cli("interfaces", "auto")
        let match = try #require(initial.firstMatch(of: /([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+\/24/))
        let prefix = String(match.1)
        try vm.cli("down")

        let project =
            automatic + "\n" + """
                  later:
                    image: alpine:3.22
                    command: [sleep, "300"]
                    networks: [explicit]
                networks:
                  automatic: {internal: true}
                  explicit:
                    internal: true
                    ipam: {config: [{subnet: \(prefix).0/24}]}
                """
        try project.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d", "auto")
        #expect(try !vm.cli("interfaces", "auto").contains("\t\(prefix)."))
        try vm.stop()
        try vm.start()
        try vm.waitForRunning("auto")
        #expect(try vm.cli("ps").contains("auto\trunning"))
        #expect(try !vm.cli("interfaces", "auto").contains("\t\(prefix)."))
        try vm.cli("up", "-d", "later")
        try checkLink(vm, "later", "eth0", "\(prefix).2")
        try vm.cli("down")
    }


    @Test func multipleInterfaces() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        let left = "left,subnet=172.29.231.0/24,internal"
        let right = "right,subnet=172.29.232.0/24,internal"
        let extra = "subnet=172.29.233.0/24,internal"

        func start(_ name: String, _ links: String...) -> [String] {
            ["up", "-d", "--restart", "unless-stopped"] + links.flatMap { ["--network", $0] }
                + [name, Sandbox.alpine, "sleep", "3600"]
        }

        let west = vm.command("netcompose", start("west", left))
        let east = vm.command("netcompose", start("east", right + ",mac=02:42:ac:1d:e8:02"))
        try west.run()
        try east.run()
        for process in [west, east] {
            try waitForExit(process, timeout: 90)
            try #require(process.terminationStatus == 0)
        }

        let middle = start("middle", left + ",ip=172.29.231.40", right + ",ip=172.29.232.41")
        try vm.run("netcompose", middle)
        try checkLink(vm, "west", "eth0", "172.29.231.2")
        try checkLink(vm, "east", "eth0", "172.29.232.2")
        try checkLink(vm, "middle", "eth0", "172.29.231.40")
        try checkLink(vm, "middle", "eth1", "172.29.232.41")
        try checkRoutes(vm)

        let ambiguous = try vm.capture(["interfaces", "-q", "middle"])
        #expect(ambiguous.code != 0)
        #expect(ambiguous.data.isEmpty)

        let conflict = start("conflict", "temp," + extra, left + ",ip=172.29.231.40")
        #expect(try vm.capture(conflict).code != 0)
        #expect(try !vm.cli("ps").contains("conflict"))
        try vm.run("netcompose", start("reuse", "other," + extra))
        try vm.cli("down", "reuse")

        try vm.cli("down", "middle")
        try vm.run("netcompose", middle)
        try checkRoutes(vm)
        try vm.stop()
        try vm.start()
        try vm.waitForRunning("east", "west", "middle")
        try checkRoutes(vm)
        try vm.cli("down")

        try vm.run("netcompose", start("mixed", left, "uplink"))
        #expect(try vm.cli("exec", "mixed", "ip", "route").contains(/default via .* dev eth0/))
        try checkLink(vm, "mixed", "eth1", "172.29.231.2")
        try vm.cli("down")

        try vm.cli("up", "-d", "--restart", "unless-stopped", "auto", "alpine:3.22", "sleep", "3600")
        let routes = try vm.cli("exec", "auto", "ip", "route")
        let gateway = try #require(routes.firstMatch(of: /default via ([0-9.]+)/))
        try vm.cli("exec", "auto", "ping", "-c", "1", "-W", "2", String(gateway.1))
        try vm.cli("down")
    }
}


extension Integration.Internet {
    @Test func outboundTCP() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        try vm.cli("up", "-d", "auto", Sandbox.alpine, "sleep", "3600")
        try vm.cli("exec", "auto", "nc", "-w", "6", "-z", "example.com", "443")
        try vm.cli("down")
    }
}


private func checkLink(_ vm: Sandbox, _ name: String, _ device: String, _ ip: String) throws {
    let address = try vm.cli("exec", name, "ip", "-4", "addr", "show", "dev", device)
    let mac = try vm.cli("exec", name, "cat", "/sys/class/net/\(device)/address")
    #expect(address.contains("inet \(ip)/24 "))
    #expect(try vm.cli("interfaces", name).contains("\(ip)/24\t\(mac)\t\(device)\t"))
}

private func checkRoutes(_ vm: Sandbox) throws {
    #expect(try vm.cli("exec", "middle", "ip", "route").contains("default via 172.29.231.1 dev eth0"))

    var devices = Set<String>()
    for (name, network, prefix, nic, host) in [
        ("west", "left", "172.29.231", "eth0", "40"),
        ("east", "right", "172.29.232", "eth1", "41"),
    ] {
        let middle = prefix + "." + host
        let route = try vm.cli("exec", "middle", "ip", "route", "get", prefix + ".2")
        #expect(route.contains(nic) && route.contains("src " + middle))

        try vm.run("/sbin/ping", ["-c", "1", "-W", "1500", middle])
        try vm.cli("exec", "middle", "ping", "-c", "1", "-W", "2", prefix + ".2")
        try vm.cli("exec", name, "ping", "-c", "1", "-W", "2", middle)
        let device = try vm.cli("interfaces", "-q", "--network", network, "middle")
        #expect(device.hasPrefix("vmenet"))
        devices.insert(device)
    }

    #expect(devices.count == 2)
    try vm.reject("exec", "west", "ping", "-c", "1", "-W", "1", "172.29.232.2")
    try vm.reject("exec", "east", "ping", "-c", "1", "-W", "1", "172.29.231.2")
}
