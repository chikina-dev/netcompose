import Domain
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import SwiftProtobuf
import Synchronization

extension BuildKitBuilder {
    public static func waitUntilReady(_ socket: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while true {
            do {
                try await withGRPCClient(transport: Control.transport(socket)) { client in
                    try await Control(client: client).checkWorker()
                }
                return
            } catch {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Problem("BuildKit startup: \(error)") }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}


struct Control: Sendable {
    typealias Transport = HTTP2ClientTransport.Posix
    let client: GRPCClient<Transport>

    static func transport(_ socket: URL) throws -> Transport {
        try .http2NIOPosix(target: .unixDomainSocket(path: socket.path), transportSecurity: .plaintext)
    }

    static func method(_ name: String) -> MethodDescriptor {
        MethodDescriptor(fullyQualifiedService: "moby.buildkit.v1.Control", method: name)
    }

    func unary<Input: Message & Sendable, Output: Message & Sendable>(
        _ method: String,
        _ message: Input,
        timeout: Duration
    ) async throws -> Output {
        var options = CallOptions.defaults
        options.timeout = timeout
        return try await client.unary(
            request: ClientRequest(message: message),
            descriptor: Self.method(method),
            serializer: ProtobufSerializer<Input>(),
            deserializer: ProtobufDeserializer<Output>(),
            options: options
        ) { try $0.message }
    }

    func checkWorker() async throws {
        let _: BKInfo = try await unary("Info", BKEmpty(), timeout: .seconds(3))
        let workers: BKWorkers = try await unary("ListWorkers", BKEmpty(), timeout: .seconds(3))
        guard
            workers.record.flatMap(\.platforms).contains(where: {
                $0.os == "linux" && $0.architecture == "arm64"
            })
        else {
            throw Problem("BuildKit has no linux/arm64 worker")
        }
    }

    func status(ref: String, diagnostics: BuildDiagnostics) async throws {
        let request = BKStatusRequest.with { $0.ref = ref }
        try await client.serverStreaming(
            request: ClientRequest(message: request),
            descriptor: Self.method("Status"),
            serializer: ProtobufSerializer<BKStatusRequest>(),
            deserializer: ProtobufDeserializer<BKStatus>(),
            options: .defaults
        ) { response in
            for try await update in response.messages { diagnostics.append(update) }
        }
    }
}


extension BKSolve {
    init(_ recipe: BuildRecipe, noCache: Bool, inputID: String) {
        self.init()
        ref = UUID().uuidString.lowercased()
        session = UUID().uuidString.lowercased()
        frontend = "dockerfile.v0"

        var attributes = [
            "context": "http://buildkit-session/" + inputID,
            "dockerfilekey": "dockerfile",
            "filename": URL(fileURLWithPath: recipe.dockerfile).lastPathComponent,
            "platform": "linux/arm64",
        ]
        attributes["target"] = recipe.target
        if noCache { attributes["no-cache"] = "" }
        for (name, value) in recipe.args { attributes["build-arg:" + name] = value }

        frontendAttrs = attributes

        exporters = [
            .with {
                $0.type = "oci"
                $0.attrs = ["tar": "true", "name": "docker.io/library/netcompose-\(ref):build"]
            }
        ]
    }
}


final class BuildDiagnostics: Sendable {
    private static let limit = 8192

    private let tail = Mutex(Data())
    private let secrets: [Data]
    private let capacity: Int

    init(arguments: [String: String]) {
        secrets = Array(Set(arguments.values.filter { !$0.isEmpty }.map { Data($0.utf8) }))
        // Retain enough prefix to recognize a value crossing the displayed boundary.
        capacity = Self.limit + (secrets.map(\.count).max() ?? 0)
    }

    func append(_ update: BKStatus) {
        tail.withLock { bytes in
            for log in update.logs {
                bytes.append(log.msg.suffix(capacity))
                if bytes.count > capacity { bytes.removeFirst(bytes.count - capacity) }
            }
        }
    }

    func failure(_ error: Error) -> Problem {
        let message = redacted(Data(String(describing: error).utf8))
        let logs = redacted(tail.withLock { $0 }).suffix(Self.limit)
        let details = logs.isEmpty ? "" : "\n" + String(decoding: logs, as: UTF8.self)
        return Problem("BuildKit: " + String(decoding: message, as: UTF8.self) + details)
    }

    private func redacted(_ input: Data) -> Data {
        var result = input
        for secret in secrets {
            var start = input.startIndex
            while let range = input.range(of: secret, in: start..<input.endIndex) {
                result.replaceSubrange(range, with: repeatElement(UInt8(ascii: "*"), count: range.count))
                start = range.lowerBound + 1
            }
        }
        return result
    }
}
