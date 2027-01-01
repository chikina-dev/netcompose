import ArgumentParser
import ComposeSpec
import Domain
import Foundation
import LocalAPI
import ServiceManager

let usage = """
    Usage: netcompose [-f FILE] [-p PROJECT] COMMAND
      system start|stop|restart|status
      config
      up [-d] [--build] [SERVICE...]
      build [--no-cache] [SERVICE...]
      pull [SERVICE...]
      images | image load OCI_DIRECTORY_OR_TAR
      down [--rmi local|all] [SERVICE...]
      start|stop|restart [SERVICE...]
      logs [-f] [SERVICE...]
      ps
      interfaces [-q|--quiet] [--network NAME] [SERVICE...]
      exec [-d|-i|-it|-T] SERVICE COMMAND [ARG...]
    Without a Compose file:
      up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]
    POLICY: no, always, unless-stopped, on-failure[:N]
    LINK: NAME[,subnet=CIDR][,ip=IPv4][,mac=MAC][,internal] or none
    Default: NAT network named default. Use the full local OCI image reference.
    """


extension Invocation {
    static func parse(
        _ input: [String],
        directory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        hasTerminal: Bool = isatty(STDIN_FILENO) == 1
    ) throws -> Invocation {
        let options = try GlobalOptions.parse(input)
        guard !options.command.isEmpty, options.command != ["image"] else { throw Problem(usage) }
        var command = try Commands.parseAsRoot(options.command)

        guard let operation = command as? Operation else {
            // ArgumentParser represents help as a command that throws a clean exit.
            try command.run()
            throw Problem(usage)
        }

        let workspace = Workspace(
            directory: directory,
            environment: environment,
            hasTerminal: hasTerminal,
            project: options.project,
            file: options.file
        )

        return try operation.resolve(in: workspace)
    }
}


/// Stop at the command name so that "logs -f" cannot change the project file.
private struct GlobalOptions: ParsableArguments {
    @Option(name: [.customShort("p"), .customLong("project-name")]) var project: String?
    @Option(name: .shortAndLong) var file: String?
    @Argument(parsing: .captureForPassthrough) var command: [String] = []

    func validate() throws {
        guard project != "", file != "" else { throw Problem(usage) }
    }
}


struct Commands: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "netcompose",
        usage: "netcompose [-f FILE] [-p PROJECT] COMMAND",
        subcommands: [
            System.self, Config.self, Up.self, Start.self, Stop.self, Restart.self, Down.self,
            Build.self, Pull.self, Images.self, Image.self,
            Ps.self, Interfaces.self, Logs.self, Exec.self,
        ]
    )
}


private struct System: Operation {
    @Argument var action: String

    func resolve(in workspace: Workspace) throws -> Invocation {
        guard workspace.file == nil else { throw Problem("system does not load a Compose file") }
        guard let command = ServiceManager.Action(rawValue: action), workspace.project == nil else {
            throw Problem("Expected system start, stop, restart or status")
        }
        return .system(command)
    }
}

private struct Config: Operation {
    func resolve(in workspace: Workspace) throws -> Invocation {
        try .config(Compose.render(workspace.requiredProject()))
    }
}

private struct Start: Operation {
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.request(.project(.start, nil, services))
    }
}

private struct Stop: Operation {
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.request(.project(.stop, nil, services))
    }
}

private struct Restart: Operation {
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.request(.project(.restart, nil, services))
    }
}

private struct Down: Operation {
    @Option var rmi: String?
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        guard let rmi else { return try workspace.request(.project(.down, nil, services)) }
        guard let mode = RemoveImages(rawValue: rmi) else { throw Problem("--rmi expects local or all") }

        return try workspace.request(.down(services, mode))
    }
}


private struct Build: Operation {
    @Flag var noCache = false
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.prepare(.build(noCache: noCache), services: services)
    }
}

private struct Pull: Operation {
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.prepare(.pull, services: services)
    }
}

private struct Images: Operation {
    func resolve(in workspace: Workspace) throws -> Invocation {
        .request(Request(project: "default", service: "", command: .imageList))
    }
}

private struct Image: ParsableCommand {
    static let configuration = CommandConfiguration(subcommands: [Load.self])

    struct Load: Operation {
        @Argument var path: String

        func resolve(in workspace: Workspace) throws -> Invocation {
            let url = URL(fileURLWithPath: path, relativeTo: workspace.directory).standardizedFileURL
            return .request(Request(project: "default", service: "", command: .loadImage(url.path)))
        }
    }
}


private struct Ps: Operation {
    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.request(.status)
    }
}

private struct Interfaces: Operation {
    static let configuration = CommandConfiguration(
        usage: "netcompose interfaces [-q|--quiet] [--network NAME] [SERVICE...]"
    )

    @Flag(name: .shortAndLong) var quiet = false
    @Option var network: [String] = []
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        guard network.count <= 1, network.first != "" else { throw Problem("Expected a single network") }
        return try workspace.request(.interfaces(services: services, network: network.first, quiet: quiet))
    }
}

private struct Logs: Operation {
    @Flag(name: .shortAndLong) var follow = false
    @Argument var services: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        try workspace.request(.logs(services, follow: follow, attached: false))
    }
}


private struct Exec: Operation {
    static let configuration = CommandConfiguration(
        usage: "netcompose exec [-d|-i|-it|-T] SERVICE COMMAND [ARG...]"
    )

    enum Terminal: EnumerableFlag {
        case tty, noTTY

        static func name(for value: Self) -> NameSpecification {
            switch value {
            case .tty: .customShort("t")
            case .noTTY: [.customShort("T"), .customLong("no-tty")]
            }
        }
    }

    @Flag(name: .shortAndLong) var detach = false
    @Flag(name: .shortAndLong) var interactive = false
    @Flag(exclusivity: .chooseLast) var terminal: Terminal?

    @Argument(parsing: .captureForPassthrough, help: .hidden) var tail: [String] = []

    func resolve(in workspace: Workspace) throws -> Invocation {
        if tail == ["--help"] || tail == ["-h"] { throw CleanExit.helpRequest(Self.self) }

        guard let service = tail.first, !service.isEmpty, !service.hasPrefix("-"), tail.count >= 2 else {
            throw Problem("exec requires SERVICE COMMAND [ARG...]")
        }

        let tty = terminal == .tty
        guard !(detach && (tty || interactive)) else {
            throw Problem("Detached exec cannot use stdin or a TTY")
        }
        if tty && !workspace.hasTerminal { throw Problem("exec -t requires a terminal") }

        let argv = Array(tail.dropFirst())
        let command: Request.Command =
            detach
            ? .detached(argv)
            : .execute(argv, interactive: interactive || tty, tty: tty)

        return try workspace.request(command, service: service)
    }
}
