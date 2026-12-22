import Darwin
import Domain
import Foundation
import Testing

extension Integration {
    @Test func composeSessions() throws {
        let vm = try Sandbox()
        let example = Sandbox.root.appendingPathComponent("Examples/two-node/compose.yml")
        try FileManager.default.copyItem(at: example, to: vm.file)
        try "MESSAGE=from-dotenv\n".write(
            to: vm.home.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )

        let yaml = try vm.cli("config")
        try vm.start(vm.alpineArchive())
        try vm.cli("up", "-d")
        #expect(try vm.cli("exec", "client", "printenv", "MESSAGE") == "from-dotenv")
        #expect(try vm.cli("exec", "client", "ip", "-4", "addr").contains("172.29.231.3/24"))
        #expect(try vm.cli("exec", "client", "ping", "-c", "1", "-W", "2", "server").contains("172.29.231.2"))

        try vm.cli("exec", "server", "sh", "-ec", "echo saved >/marker")
        try yaml.write(to: vm.file, atomically: true, encoding: .utf8)
        try vm.cli("up", "-d")
        try yaml.replacingOccurrences(of: "from-dotenv", with: "changed")
            .write(to: vm.file, atomically: true, encoding: .utf8)
        #expect(try vm.reject("up", "-d").contains("client: environment"))
        try yaml.write(to: vm.file, atomically: true, encoding: .utf8)

        try checkStreams(vm)
        try checkTerminal(vm)
        try checkForeground(vm)

        try vm.cli("stop")
        try vm.cli("start")
        #expect(try vm.cli("exec", "server", "cat", "/marker") == "saved")
        try vm.cli("down")
        #expect(try vm.cli("ps").split(separator: "\n").count == 1)
    }
}


private func checkStreams(_ vm: Sandbox) throws {
    let output = try vm.capture(["exec", "server", "sh", "-c", "echo hello; echo err >&2; exit 23"])
    #expect(output.code == 23)
    #expect(output.text == "hello")
    #expect(output.diagnostic == "err\n")

    let bytes = Data((0..<(512 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
    for pipe in [false, true] {
        let echo = try vm.capture(["exec", "-i", "server", "cat"], input: bytes, pipe: pipe)
        #expect(echo.code == 0)
        #expect(echo.data == bytes)
    }

    try vm.cli("exec", "-d", "server", "sh", "-c", "echo detached; echo diagnostic >&2")
    try eventually { try vm.cli("logs", "server").contains("detached") }
    #expect(try vm.capture(["logs", "server"]).diagnostic.contains("diagnostic"))

    try watch(vm, ["logs", "-f", "server"]) { output in
        try expectOutput("detached", on: output)
        try vm.cli("exec", "-d", "server", "echo", "new-line")
        try expectOutput("new-line", on: output)
    }

    var pid = ""
    try watch(vm, ["exec", "server", "sh", "-ec", "echo $$; exec sleep 600"]) { output in
        pid = try expectOutput("\n", on: output).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(Int(pid) != nil)
    }
    try vm.cli(
        "exec",
        "server",
        "timeout",
        "5",
        "sh",
        "-ec",
        "while test -d /proc/$1; do sleep 0.1; done",
        "check",
        pid
    )
}


private func checkForeground(_ vm: Sandbox) throws {
    try watch(vm, ["up"]) { try expectOutput("detached", on: $0) }
    try eventually { try vm.cli("ps").components(separatedBy: "\tstopped").count == 3 }

    try vm.cli("start")
    try watch(vm, ["up"]) { output in
        try expectOutput("detached", on: output)
        try vm.cli("down", "client")
        try vm.cli("up", "-d", "client")
    }
    try eventually { try vm.cli("ps").contains("server\tstopped") }
    #expect(try vm.cli("ps").contains("client\trunning"))
}

private func watch(_ vm: Sandbox, _ args: [String], body: (FileHandle) throws -> Void) throws {
    let process = vm.command("netcompose", args)
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    defer {
        if process.isRunning { process.terminate() }
    }

    try body(output.fileHandleForReading)
    process.interrupt()
    try waitForExit(process)
}


private func checkTerminal(_ vm: Sandbox) throws {
    var master: Int32 = -1
    var slave: Int32 = -1
    try #require(openpty(&master, &slave, nil, nil, nil) == 0)
    let console = FileHandle(fileDescriptor: master, closeOnDealloc: true)
    let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)

    var before = termios()
    try #require(tcgetattr(slave, &before) == 0)
    let process = vm.command("netcompose", ["exec", "-it", "server", "sh"])
    process.standardInput = terminal
    process.standardOutput = terminal
    process.standardError = terminal
    try process.run()
    defer { if process.isRunning { process.terminate() } }

    try expectOutput("#", on: console)
    var size = winsize(ws_row: 37, ws_col: 91, ws_xpixel: 0, ws_ypixel: 0)
    try #require(ioctl(slave, TIOCSWINSZ, &size) == 0)
    kill(process.processIdentifier, SIGWINCH)
    try console.write(
        contentsOf: Data(
            "until [ \"$(stty size)\" = '37 91' ]; do sleep 0.1; done; echo READY-$((3+4))\n".utf8
        )
    )
    try expectOutput("READY-7", on: console)
    try console.write(contentsOf: Data("exit 42\n".utf8))
    try waitForExit(process)
    #expect(process.terminationStatus == 42)

    var after = termios()
    try #require(tcgetattr(slave, &after) == 0)
    // Darwin sets PENDIN when switching back to canonical mode.
    before.c_lflag &= ~tcflag_t(PENDIN)
    after.c_lflag &= ~tcflag_t(PENDIN)
    #expect(memcmp(&before, &after, MemoryLayout<termios>.size) == 0)
}

@discardableResult
private func expectOutput(_ text: String, on handle: FileHandle) throws -> String {
    var output = ""
    var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
    try eventually {
        guard poll(&fd, 1, 100) > 0 else { return false }
        let bytes = handle.availableData
        guard !bytes.isEmpty else { throw Problem("Stream closed while waiting for \(text): \(output)") }
        output += String(decoding: bytes, as: UTF8.self)
        return output.contains(text)
    }
    return output
}
