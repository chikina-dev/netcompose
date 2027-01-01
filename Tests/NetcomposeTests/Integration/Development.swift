import Darwin
import Domain
import Foundation
import Testing

extension Integration.Core {
    @Test func mountsNamesAndForwarding() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())

        let port = try reservePort()
        let message = vm.home.appendingPathComponent("input/message")
        let result = vm.home.appendingPathComponent("data/result")
        try FileManager.default.createDirectory(
            at: message.deletingLastPathComponent(),
            withIntermediateDirectories: false
        )
        try project(port: port, address: 8).write(to: vm.file, atomically: true, encoding: .utf8)

        #expect(try vm.reject("up", "-d", "client").contains("Missing bind source"))
        #expect(!FileManager.default.fileExists(atPath: message.path))
        try Data("original".utf8).write(to: message)
        try vm.cli("up", "-d", "client", "private")
        let boot = try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id")

        try vm.cli("exec", "client", "sh", "-ec", "cat /message > /data/result; ! echo wrong > /message")
        #expect(try String(contentsOf: message, encoding: .utf8) == "original")
        #expect(try String(contentsOf: result, encoding: .utf8) == "original")
        try Data("host update".utf8).write(to: result)
        try eventually { try vm.cli("exec", "client", "cat", "/data/result") == "host update" }

        // Occupy the second endpoint. Failure must release the first listener too.
        try withSocket(SOCK_DGRAM, port, bind: true) { _ in
            #expect(try vm.reject("up", "-d", "app").contains("127.0.0.1:\(port)/udp"))
            try checkFree(SOCK_STREAM, port)
        }
        try expectApp(vm, address: nil)

        try vm.cli("up", "-d", "app")
        try expectApp(vm, address: "172.29.237.8")
        #expect(try vm.cli("exec", "client", "cat", "/etc/resolv.conf").contains("nameserver 172.29.237.1"))
        #expect(try !vm.cli("exec", "app", "cat", "/etc/hosts").contains(" private"))
        #expect(try !vm.cli("exec", "private", "cat", "/etc/hosts").contains(" app"))

        try waitForListener(vm, port: 8080)
        let startup = try vm.cli("exec", "app", "cat", "/tmp/startup-hosts")
        let lines = startup.split(separator: "\n")
        try #require(lines.contains("172.29.237.8 app"))
        try #require(lines.contains { $0.hasPrefix("172.29.237.") && $0.hasSuffix(" client") })
        try #require(!lines.contains { $0.hasSuffix(" private") })
        for _ in 0..<10 { try tcpEcho(port) }
        try vm.cli("exec", "-d", "app", "nc", "-u", "-l", "-p", "8081", "-e", "cat")
        try waitForListener(vm, port: 8081)
        try udpEcho(port)
        try checkOtherProject(vm, port: port)

        try vm.cli("stop", "app")
        try checkFree(SOCK_STREAM, port)
        try checkFree(SOCK_DGRAM, port)
        try expectApp(vm, address: nil)
        try vm.cli("start", "app")
        try waitForListener(vm, port: 8080)
        try tcpEcho(port)
        try vm.cli("restart", "app")
        try waitForListener(vm, port: 8080)
        try tcpEcho(port)

        try project(port: port, address: 9).write(to: vm.file, atomically: true, encoding: .utf8)
        #expect(try vm.reject("up", "-d").contains("Configuration changed"))
        try vm.cli("down", "app")
        try expectApp(vm, address: nil)
        try vm.cli("up", "-d")
        try expectApp(vm, address: "172.29.237.9")
        #expect(try vm.cli("exec", "client", "cat", "/proc/sys/kernel/random/boot_id") == boot)

        try vm.stop()
        try vm.start()
        try vm.waitForRunning("client", "app", "private")
        try expectApp(vm, address: "172.29.237.9")
        try waitForListener(vm, port: 8080)
        try tcpEcho(port)
        #expect(try vm.cli("exec", "client", "cat", "/message") == "original")

        try vm.cli("down")
        try vm.cli("down")
        try checkFree(SOCK_STREAM, port)
        try checkFree(SOCK_DGRAM, port)
        #expect(try String(contentsOf: message, encoding: .utf8) == "original")
        #expect(try String(contentsOf: result, encoding: .utf8) == "host update")
    }
}


private func project(port: UInt16, address: Int) -> String {
    """
    name: dev
    x-base: &base
      image: alpine:3.22
      command: [sleep, "3600"]
      restart: unless-stopped
    services:
      client:
        <<: *base
        networks: [left, right]
        dns: ["172.29.237.1"]
        volumes:
          - ./data:/data
          - type: bind
            source: ./input/message
            target: /message
            read_only: true
            bind: {create_host_path: false}
      app:
        <<: *base
        command: [sh, -ec, 'cat /etc/hosts > /tmp/startup-hosts; exec nc -lk -p 8080 -e cat']
        networks:
          left: {ipv4_address: 172.29.237.\(address)}
        ports:
          - "127.0.0.1:\(port):8080"
          - {target: 8081, protocol: udp, published: "\(port)", host_ip: 127.0.0.1}
      private:
        <<: *base
        networks: [right]
    networks:
      left:
        internal: true
        ipam: {config: [{subnet: 172.29.237.0/24}]}
      right:
        internal: true
        ipam: {config: [{subnet: 172.29.238.0/24}]}
    """
}

private func expectApp(_ vm: Sandbox, address: String?) throws {
    try eventually {
        let hosts = try vm.cli("exec", "client", "cat", "/etc/hosts")
        let records = hosts.split(separator: "\n").filter { $0.hasSuffix(" app") }
        return records.map(String.init) == (address.map { [$0 + " app"] } ?? [])
    }
    if let address {
        #expect(try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "app").contains(address))
    }
}

private func checkOtherProject(_ vm: Sandbox, port: UInt16) throws {
    let file = vm.home.appendingPathComponent("other.yml")
    let yaml = """
        name: other
        services:
          app:
            image: alpine:3.22
            command: [sleep, "3600"]
            networks: [left]
        networks:
          left:
            internal: true
            ipam: {config: [{subnet: 172.29.239.0/24}]}
        """
    let conflict = yaml.replacingOccurrences(of: "    image:", with: "    ports: ['\(port):80']\n    image:")
    try conflict.write(to: file, atomically: true, encoding: .utf8)
    #expect(try vm.reject("-f", file.path, "up", "-d").contains("127.0.0.1:\(port)"))
    #expect(try vm.cli("-f", file.path, "ps").split(separator: "\n").count == 1)
    try tcpEcho(port)

    try yaml.write(to: file, atomically: true, encoding: .utf8)
    try vm.cli("-f", file.path, "up", "-d")
    try expectApp(vm, address: "172.29.237.8")
    let hosts = try vm.cli("-f", file.path, "exec", "app", "cat", "/etc/hosts")
    #expect(hosts.contains("172.29.239.") && !hosts.contains("172.29.237."))
    try vm.cli("-f", file.path, "down")
}


private func withSocket<T>(
    _ kind: Int32,
    _ port: UInt16,
    bind: Bool = false,
    body: (FileHandle) throws -> T
) throws -> T {
    let fd = socket(AF_INET, kind, 0)
    try #require(fd >= 0)
    defer { close(fd) }

    var enabled: Int32 = 1
    let size = socklen_t(MemoryLayout.size(ofValue: enabled))
    try #require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, size) == 0)

    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    let length = socklen_t(MemoryLayout<timeval>.size)
    try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0)
    try #require(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, length) == 0)

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    address.sin_port = port.bigEndian
    let operation = bind ? Darwin.bind : Darwin.connect
    let code = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            operation(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard code == 0 else { throw Problem("Loopback port \(port): \(String(cString: strerror(errno)))") }
    return try body(FileHandle(fileDescriptor: fd, closeOnDealloc: false))
}

private func reservePort() throws -> UInt16 {
    try withSocket(SOCK_STREAM, 0, bind: true) { file in
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout.size(ofValue: address))
        let code = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(file.fileDescriptor, $0, &size)
            }
        }
        try #require(code == 0)
        let port = UInt16(bigEndian: address.sin_port)
        try checkFree(SOCK_DGRAM, port)
        return port
    }
}

private func checkFree(_ kind: Int32, _ port: UInt16) throws {
    try withSocket(kind, port, bind: true) { _ in }
}

private func waitForListener(_ vm: Sandbox, port: UInt16) throws {
    try eventually {
        try vm.cli("exec", "app", "netstat", "-ln").contains(":\(port) ")
    }
}

private func tcpEcho(_ port: UInt16) throws {
    let payload = Data((0..<(128 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
    try withSocket(SOCK_STREAM, port) { socket in
        try socket.write(contentsOf: payload)
        try #require(shutdown(socket.fileDescriptor, SHUT_WR) == 0)
        let response = try socket.readToEnd()
        try #require(response == payload)
    }
}

private func udpEcho(_ port: UInt16) throws {
    try withSocket(SOCK_DGRAM, port) { socket in
        for data in [Data("alpha".utf8), Data("beta".utf8)] {
            try socket.write(contentsOf: data)
            #expect(try socket.read(upToCount: data.count) == data)
        }
    }
}


extension Integration.Core {
    @Test func stoppingPreservesExistingRelayOnly() async throws {
        let vm = try Sandbox()
        try vm.start(await vm.alpineArchive())
        let port = try reservePort()
        let control = vm.home.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false)
        let signal = control.appendingPathComponent("stopping")
        let release = control.appendingPathComponent("release")
        try """
        name: stop-access
        services:
          app:
            image: alpine:3.22
            command: [sh, -c, 'echo ready; exec nc -lk -p 8080 -e cat']
            networks: [lan]
            ports:
              - "127.0.0.1:\(port):8080"
              - "127.0.0.1:\(port):8081/udp"
          web:
            image: alpine:3.22
            network_mode: none
            depends_on: [app]
            volumes: ["./control:/control"]
            command:
              - sh
              - -c
              - |
                trap 'touch /control/stopping; while [ ! -f /control/release ]; do sleep 0.05; done; exit' TERM
                touch /control/ready
                while true; do sleep 0.05; done
        networks:
          lan:
            internal: true
            ipam: {config: [{subnet: 172.29.237.0/24}]}
        """.write(to: vm.file, atomically: true, encoding: .utf8)

        try vm.cli("up", "-d")
        try waitForListener(vm, port: 8080)
        try vm.cli("exec", "-d", "app", "nc", "-u", "-l", "-p", "8081", "-e", "cat")
        try waitForListener(vm, port: 8081)
        try eventually {
            FileManager.default.fileExists(atPath: control.appendingPathComponent("ready").path)
        }

        try withSocket(SOCK_STREAM, port) { tcp in
            try withSocket(SOCK_DGRAM, port) { udp in
                try requireEcho(tcp, "a")
                try requireEcho(udp, "b")
                let stop = vm.command("netcompose", ["stop"])
                try stop.run()
                defer { try? Data().write(to: release) }
                try eventually { FileManager.default.fileExists(atPath: signal.path) }

                try #require(try vm.cli("ps").contains("app\tstopping"))
                try #require(try vm.cli("logs", "app") == "ready")
                try withSocket(SOCK_STREAM, port) { try requireClosedRelay($0, datagram: false) }
                try withSocket(SOCK_DGRAM, port) { try requireClosedRelay($0, datagram: true) }
                try requireEcho(tcp, "c")
                try requireEcho(udp, "d")
                try #require(stop.isRunning)

                try Data().write(to: release)
                try waitForExit(stop, timeout: 30)
                try #require(stop.terminationStatus == 0)
            }
        }
        try vm.cli("start", "app")
        try waitForListener(vm, port: 8080)
        try tcpEcho(port)
        try vm.cli("down")
    }
}


private func requireEcho(_ socket: FileHandle, _ text: String) throws {
    let data = Data(text.utf8)
    try socket.write(contentsOf: data)
    try #require(try socket.read(upToCount: data.count) == data)
}

private func requireClosedRelay(_ socket: FileHandle, datagram: Bool) throws {
    // The host listener may complete a TCP handshake before rejecting the relay.
    let fd = socket.fileDescriptor
    var byte: UInt8 = 65
    if send(fd, &byte, 1, 0) != 1 {
        try #require(errno == EPIPE || errno == ECONNRESET)
        return
    }
    var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    let ready = poll(&event, 1, datagram ? 200 : 800)
    if datagram && ready == 0 { return }
    try #require(ready == 1)
    let count = recv(fd, &byte, 1, 0)
    try #require(count == 0 || (count == -1 && (errno == ECONNRESET || errno == ECONNREFUSED)))
}
