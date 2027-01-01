import ArgumentParser
import Domain
import Foundation
import LocalAPI
import ServiceManager

private func stream(_ request: Request) throws -> Int32 {
    func transfer() throws -> Int32 {
        try Transport.stream(request, home: Transport.home) { data, stderr in
            try (stderr ? FileHandle.standardError : .standardOutput).write(contentsOf: data)
        }
    }

    if case .execute(_, _, true) = request.command {
        return try TerminalSession().run(transfer)
    }
    return try transfer()
}

private func run(_ invocation: Invocation) throws -> Int32 {
    var request: Request
    switch invocation {
    case .system(let action):
        print(try ServiceManager(home: Transport.home).run(action))
        return 0

    case .config(let yaml):
        print(yaml, terminator: "")
        return 0

    case .request(let command):
        request = command
    }

    request.build = try ServiceManager.build()
    if request.streams { return try stream(request) }

    let reply = try Transport.call(request, home: Transport.home)
    FileHandle.standardOutput.write(Data(reply.stdout.utf8))
    FileHandle.standardError.write(Data(reply.stderr.utf8))

    return reply.code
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
