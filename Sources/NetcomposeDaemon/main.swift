import AppleRuntime
import Domain
import Foundation
import LocalAPI

private func launchAgent() throws -> Data {
    let env = ProcessInfo.processInfo.environment
    let executable = env["NETCOMPOSE_DAEMON"] ?? Bundle.main.executablePath ?? CommandLine.arguments[0]
    let home = Transport.home
    let settings: [String: Any] = [
        "Label": env["NETCOMPOSE_LABEL"] ?? "local.netcompose.daemon",
        "ProgramArguments": [URL(fileURLWithPath: executable).standardizedFileURL.path],
        "EnvironmentVariables": ["NETCOMPOSE_HOME": home.path],
        "RunAtLoad": true,
        "KeepAlive": true,
        "ExitTimeOut": 30,
        "StandardErrorPath": home.appendingPathComponent("daemon.log").path,
    ]

    return try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
}


func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--print-launch-agent"] {
        try FileHandle.standardOutput.write(contentsOf: launchAgent())
        return
    }

    let layout: URL?
    if args.isEmpty {
        layout = nil
    } else if args.count == 2, args[0] == "--oci" {
        layout = URL(fileURLWithPath: args[1])
    } else {
        throw Problem("Usage: netcomposed [--oci PATH | --print-launch-agent]")
    }

    umask(0o077)
    let home = Transport.home
    let listener = try Listener(home: home)
    defer { listener.close() }

    let (signals, continuation) = AsyncStream<Int32>.makeStream()
    let sources = [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { continuation.yield(number) }
        source.activate()
        return source
    }
    defer { for source in sources { source.cancel() } }


    let kernel = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support/com.apple.container/kernels/default.kernel-arm64"
    )
    let runtime = try await AppleRuntime(home: home, layout: layout, kernel: kernel)
    let daemon = Daemon(home: home, runtime: runtime, catalog: runtime.catalog)
    try await daemon.restore()

    listener.serve(
        streaming: { request, io in await daemon.stream(request, io: io) },
        { request in
            await daemon.handle(request)
        }
    )


    for await _ in signals { break }

    listener.close()
    try await daemon.shutdown()
}


do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("netcomposed: \(error)\n".utf8))
    exit(1)
}
