import Domain
import Foundation
import LocalAPI
import Testing

@testable import Netcompose

private func request(_ input: [String]) throws -> Request {
    guard case .request(let result) = try Invocation.parse(["-p", "demo"] + input) else {
        throw Problem("Expected a daemon request")
    }
    return result
}


@Test(arguments: [["recover"], ["recover", "--dry-run"], ["status", "--dry-run"]])
func systemRejectsObsoleteRecoveryCommands(_ arguments: [String]) {
    #expect(throws: (any Error).self) { try Invocation.parse(["system"] + arguments) }
}


@Test func execPassesGuestArgumentsVerbatim() throws {
    let guest = ["sh", "-c", "printf '%s' \"$1\"", "--", "-it", "--help", "-p", ""]
    let attached = try request(["exec", "-i", "-T", "app"] + guest)
    #expect(attached.project == "demo")
    #expect(attached.service == "app")

    guard case .execute(let argv, true, false) = attached.command else {
        throw Problem("Expected interactive exec without a TTY")
    }
    #expect(argv == guest)

    let background = try request(["exec", "-d", "app"] + guest)
    guard case .detached(let argv) = background.command else {
        throw Problem("Expected detached exec")
    }
    #expect(argv == guest)
}


@Test func commandOptionsStayLocal() throws {
    let logs = try request(["logs", "-f", "app"])
    guard case .logs(["app"], true, false) = logs.command else {
        throw Problem("Expected follow mode")
    }

    let nic = try request(["interfaces", "a", "--network", "lab", "-q", "b"])
    guard case .interfaces(["a", "b"], "lab", true) = nic.command else {
        throw Problem("Expected a network filter")
    }

    let down = try request(["down", "--rmi", "local", "app"])
    guard case .down(["app"], .local) = down.command else {
        throw Problem("Expected scoped image removal")
    }
}


@Test func composeUpAndImageCommands() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/two-node/compose.yml")
    let options = ["-f", file.path, "-p", "override"]

    guard case .request(let start) = try Invocation.parse(options + ["up", "client", "--build"]),
        case .foregroundUp(let project, ["client"], true) = start.command
    else { throw Problem("Expected foreground up") }

    #expect(start.streams)
    #expect(start.project == "override")
    #expect(project.name == start.project)

    guard case .request(let build) = try Invocation.parse(options + ["build", "--no-cache", "server"]),
        case .prepareImages(_, .build(noCache: true), ["server"]) = build.command
    else { throw Problem("Expected a selected build") }

    guard case .request(let images) = try Invocation.parse(["-f", "/missing", "images"]),
        case .imageList = images.command
    else { throw Problem("Image listing must ignore the Compose file") }
}


@Test(arguments: [
    ["exec", "-d", "-i", "app", "sh"], ["exec", "app"], ["exec", "-z", "app", "sh"],
    ["interfaces", "--network", "a", "--network", "b"], ["logs", "-z"], ["ps", "app"],
    ["down", "--rmi", "unknown"], ["start", "--build"], ["image", "load"], ["image"], [], ["unknown"],
])
func rejectsInvalidCommand(_ input: [String]) {
    #expect(throws: (any Error).self) { try request(input) }
}


@Test func commandsChooseWhenToReadCompose() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    let file = directory.appendingPathComponent("compose.yml")
    try "services: [".write(to: file, atomically: true, encoding: .utf8)

    let options = ["-p", "demo"]
    guard case .request(let request) = try Invocation.parse(options + ["down"], directory: directory) else {
        throw Problem("Expected down to use the stored project")
    }
    #expect(request.project == "demo")
    #expect(throws: (any Error).self) { try Invocation.parse(options + ["up", "-d"], directory: directory) }
    #expect(throws: (any Error).self) {
        try Invocation.parse(options + ["-f", "compose.yml", "down"], directory: directory)
    }

    try "name: demo\nservices: {app: {image: alpine}}".write(to: file, atomically: true, encoding: .utf8)
    guard case .request(let up) = try Invocation.parse(["up", "-d"], directory: directory, environment: [:]),
        case .up(let project, [], false) = up.command
    else { throw Problem("Expected implicit Compose discovery") }

    #expect(project.name == "demo")
    #expect(!up.streams)
}


@Test func standaloneUpKeepsGuestFlagsAndMultipleNetworks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    let args = [
        "up", "-d", "--network", "lan,ip=172.16.2.3,internal", "--network", "wan",
        "node", "example:local", "sh", "-c", "--help", "--network", "none",
    ]

    guard case .request(let request) = try Invocation.parse(args, directory: directory, environment: [:]),
        case .lifecycle(.up, let spec?) = request.command
    else { throw Problem("Expected standalone up") }

    #expect(request.service == "node")
    #expect(spec.image == "docker.io/library/example:local")
    #expect(spec.command == ["sh", "-c", "--help", "--network", "none"])
    #expect(spec.networks.map { $0.network.name } == ["lan", "wan"])
    #expect(spec.networks.first?.network.internalOnly == true)
    #expect(spec.networks.first?.ip == "172.16.2.3")
}


@Test(arguments: ["-it", "-ti"])
func combinedTerminalFlags(_ flag: String) throws {
    let args = ["-p", "demo", "exec", flag, "app", "sh"]

    #expect(throws: Problem.self) { try Invocation.parse(args, hasTerminal: false) }
    guard case .request(let request) = try Invocation.parse(args, hasTerminal: true),
        case .execute(["sh"], true, true) = request.command
    else { throw Problem("Expected interactive TTY") }
}


@Test(arguments: [
    "", "none,ip=10.0.0.2", "lan,", "lan,ip=", "lan,ip=a,ip=b", "lan,internal=false", "lan,driver=x",
])
func rejectsInvalidStandaloneLink(_ network: String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    let input = ["up", "-d", "--network", network, "app", "alpine:local"]

    #expect(throws: (any Error).self) { try Invocation.parse(input, directory: directory) }
}
