import Domain
import Foundation

public protocol ContainerTool: Sendable {
    func run(_ args: [String]) async throws
}

public protocol Builder: Sendable {
    func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws
}


/// Invoke the installed CLI without passing build paths or arguments through a shell.
public struct InstalledContainer: ContainerTool {
    public init() {}

    public func run(_ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                do {
                    try runBlocking(args)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func runBlocking(_ args: [String]) throws {
        let candidates = ["/usr/local/bin/container", "/opt/homebrew/bin/container"]
        guard let binary = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Problem("Apple container CLI is not installed")
        }

        let command = Process()
        command.executableURL = URL(fileURLWithPath: binary)
        command.arguments = args
        command.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        command.standardError = pipe
        command.standardOutput = pipe

        try command.run()
        var tail = Data()
        while let data = try pipe.fileHandleForReading.read(upToCount: 65536), !data.isEmpty {
            tail.append(data)
            if tail.count > 8192 { tail.removeFirst(tail.count - 8192) }
        }
        command.waitUntilExit()

        if command.terminationStatus != 0 {
            var diagnostic = String(decoding: tail, as: UTF8.self)
            for i in args.indices where i > 0 && args[i - 1] == "--build-arg" {
                if let separator = args[i].firstIndex(of: "=") {
                    let value = String(args[i][args[i].index(after: separator)...])
                    if !value.isEmpty { diagnostic = diagnostic.replacingOccurrences(of: value, with: "***") }
                }
            }

            throw Problem("container \(args.first ?? "") exited \(command.terminationStatus): \(diagnostic)")
        }
    }
}


public struct AppleBuilder: Builder {
    private let tool: any ContainerTool

    public init(tool: any ContainerTool = InstalledContainer()) { self.tool = tool }

    public func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
        var directory: ObjCBool = false
        guard recipe.context.hasPrefix("/"), recipe.dockerfile.hasPrefix("/"),
            FileManager.default.fileExists(atPath: recipe.context, isDirectory: &directory),
            directory.boolValue,
            FileManager.default.isReadableFile(atPath: recipe.dockerfile)
        else {
            throw Problem("Cannot read build context or Dockerfile: \(recipe.context), \(recipe.dockerfile)")
        }

        let tag = "netcompose-tmp-\(UUID().uuidString.lowercased()):build"
        var args = [
            "build",
            "--platform", "linux/arm64",
            "--progress", "plain",
            "--file", recipe.dockerfile,
            "--tag", tag,
        ]

        if noCache { args.append("--no-cache") }
        if let target = recipe.target { args += ["--target", target] }
        for (key, value) in recipe.args.sorted(by: { $0.key < $1.key }) {
            args += ["--build-arg", "\(key)=\(value)"]
        }
        args.append(recipe.context)


        var failure: Error?
        do {
            try await tool.run(args)
            try await tool.run(["image", "save", "--platform", "linux/arm64", "--output", archive.path, tag])
        } catch {
            failure = error
        }

        do {
            try await tool.run(["image", "delete", "--force", tag])
        } catch {
            let reason = failure.map { "\($0)\n" } ?? ""
            throw Problem("\(reason)Could not remove temporary image \(tag): \(error)")
        }

        if let failure { throw failure }
    }
}
