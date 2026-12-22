import Foundation
import Testing

extension Integration {
    @Test func multipleInterfaces() throws {
        let vm = try Sandbox()
        try vm.start(vm.alpineArchive())
        let left = "left,subnet=172.29.231.0/24,internal"
        let right = "right,subnet=172.29.232.0/24,internal"
        let extra = "subnet=172.29.233.0/24,internal"

        func start(_ name: String, _ links: String...) -> [String] {
            ["up", "-d", "--restart", "unless-stopped"] + links.flatMap { ["--network", $0] }
                + [name, Self.alpine, "sleep", "3600"]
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
        try checkRoutes(vm)
        try vm.cli("down")

        try vm.run("netcompose", start("mixed", left, "uplink"))
        #expect(try vm.cli("exec", "mixed", "ip", "route").contains(/default via .* dev eth0/))
        try checkLink(vm, "mixed", "eth1", "172.29.231.2")
        try vm.cli("down")

        try vm.run("netcompose", start("auto"))
        let routes = try vm.cli("exec", "auto", "ip", "route")
        let gateway = try #require(routes.firstMatch(of: /default via ([0-9.]+)/))
        try vm.cli("exec", "auto", "ping", "-c", "1", "-W", "2", String(gateway.1))
        if vm.environment["NETCOMPOSE_TEST_INTERNET"] == "1" {
            try vm.cli("exec", "auto", "nc", "-w", "6", "-z", "example.com", "443")
        }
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
