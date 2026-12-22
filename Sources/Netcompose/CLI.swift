import ArgumentParser
import Domain
import Foundation
import LocalAPI

private func stream(_ request: Request) throws -> Int32 {
    try Transport.stream(request, home: Transport.home) { data, stderr in
        try (stderr ? FileHandle.standardError : .standardOutput).write(contentsOf: data)
    }
}

private func run(_ invocation: Invocation) throws -> Int32 {
    let request: Request
    switch invocation {
    case .config(let yaml):
        print(yaml, terminator: "")
        return 0

    case .request(let command), .foreground(let command):
        request = command
    }

    if request.streams { return try stream(request) }

    let reply = try Transport.call(request, home: Transport.home)
    FileHandle.standardOutput.write(Data(reply.stdout.utf8))
    FileHandle.standardError.write(Data(reply.stderr.utf8))

    guard reply.code == 0, case .foreground = invocation else { return reply.code }

    guard let identities = reply.identities else {
        throw Problem("Daemon does not support foreground identities. Restart netcomposed.")
    }

    let follow = Request.Command.logs(identities.keys.sorted(), follow: true, attached: true)
    return try stream(Request(project: request.project, service: "", command: follow, identities: identities))
}


func runCLI() {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--help"] || args.isEmpty {
        print(usage)
        return
    }

    do {
        exit(try run(Invocation.parse(args)))
    } catch {
        if Commands.exitCode(for: error) == .success {
            Commands.exit(withError: error)
        }
        let message = Commands.message(for: error)
        FileHandle.standardError.write(Data("netcompose: \(message)\n".utf8))
        exit(1)
    }
}
