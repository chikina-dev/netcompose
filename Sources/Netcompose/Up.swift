import ArgumentParser
import Domain
import LocalAPI
import SpecRules

struct Up: Operation {
    static let configuration = CommandConfiguration(
        usage: "netcompose up [-d] [--build] [SERVICE...]",
        discussion:
            "Without a Compose file, use up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]"
    )

    @Argument(parsing: .captureForPassthrough, help: .hidden) var arguments: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        if arguments == ["--help"] || arguments == ["-h"] { throw CleanExit.helpRequest(Self.self) }

        guard let project = try workspace.loadProject() else {
            let options = try StandaloneUp.parse(arguments)
            return try .request(options.request(project: workspace.defaultName))
        }

        let options = try ComposeUp.parse(arguments)
        let command: Request.Command =
            options.detach
            ? .up(project, selected: options.services, build: options.build)
            : .foregroundUp(project, selected: options.services, build: options.build)
        return .request(Request(project: project.name, service: "", command: command))
    }

    private struct ComposeUp: ParsableArguments {
        @Flag(name: .shortAndLong) var detach = false
        @Flag var build = false
        @Argument var services: [String] = []
    }
}


private struct StandaloneUp: ParsableArguments {
    @Flag(name: .customShort("d")) var detach = false
    @Option var restart: String?
    @Option var network: [String] = []

    @Argument(parsing: .captureForPassthrough) var tail: [String] = []

    func request(project: String) throws -> Request {
        guard detach, let service = tail.first, !service.isEmpty, !service.hasPrefix("-"),
            tail.count >= 2, !tail[1].isEmpty
        else { throw Problem("Standalone up requires -d SERVICE IMAGE [COMMAND...]") }

        let names = network.isEmpty ? ["default"] : network
        let spec = try Spec(
            image: ImageName.normalize(tail[1]),
            command: Array(tail.dropFirst(2)),
            restart: RestartPolicy(restart ?? "no"),
            networks: names == ["none"] ? [] : names.map(attachment)
        )

        return Request(project: project, service: service, command: .lifecycle(.up, spec))
    }
}


private func attachment(_ input: String) throws -> Attachment {
    let parts = input.split(separator: ",", omittingEmptySubsequences: false)
    guard let name = parts.first, !name.isEmpty, name != "none" else {
        throw Problem("Expected a network name")
    }

    var options = [Substring: String]()
    for part in parts.dropFirst() {
        let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = pair[0]
        guard options[key] == nil else { throw Problem("Duplicate network option: \(key)") }

        switch key {
        case "internal" where pair.count == 1:
            options[key] = "true"

        case "ip", "mac", "subnet":
            guard pair.count == 2, !pair[1].isEmpty else { throw Problem("Missing value for \(key)") }
            options[key] = String(pair[1])

        default: throw Problem("Invalid network option: \(part)")
        }
    }

    let network = NetworkConfig(
        name: String(name),
        subnet: options["subnet"],
        internalOnly: options["internal"] != nil
    )
    return Attachment(network, ip: options["ip"], mac: options["mac"])
}
