import Domain
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import NIOCore
import NIOPosix

/// BuildKit initiates HTTP/2 calls inside Control.Session. Forward the byte stream
/// to a private Unix listener so gRPC Swift owns framing and flow control.
struct BuildSession: Sendable {
    let solve: BKSolve
    let transfers: Transfers
    let diagnostics: BuildDiagnostics

    func run(at endpoint: URL) async throws {
        // Keep the socket path below Darwin's limit even for long project names.
        let directory = try privateDirectory(in: URL(fileURLWithPath: "/private/tmp"))
        defer { _ = rmdir(directory.path) }

        try await withGRPCClient(transport: Control.transport(endpoint)) { client in
            try await serve(
                socket: directory.appendingPathComponent("rpc.sock"),
                control: Control(client: client)
            )
        }
    }

    private func serve(socket: URL, control: Control) async throws {
        defer { _ = unlink(socket.path) }
        let server = HTTP2ServerTransport.Posix.http2NIOPosix(
            address: .unixDomainSocket(path: socket.path),
            transportSecurity: .plaintext
        )
        try await withGRPCServer(transport: server, services: [transfers]) { server in
            _ = try await server.transport.listeningAddress
            let bridge = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(unixDomainSocketPath: socket.path) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
            // The only peer is connected. Leave no address behind during a long Solve.
            _ = unlink(socket.path)
            _ = rmdir(socket.deletingLastPathComponent().path)
            try await execute(control, over: bridge)
        }
    }


    private enum Event { case statusEnded, solved }

    private func execute(
        _ control: Control,
        over bridge: NIOAsyncChannel<ByteBuffer, ByteBuffer>
    ) async throws {
        try await bridge.executeThenClose { inbound, outbound in
            try await withThrowingTaskGroup(of: Event.self) { tasks in
                tasks.addTask {
                    try await tunnel(inbound, outbound, control: control)
                    throw Problem("BuildKit closed the session during the build")
                }
                tasks.addTask {
                    try await control.status(ref: solve.ref, diagnostics: diagnostics)
                    return .statusEnded
                }
                tasks.addTask {
                    let _: BKEmpty = try await control.unary("Solve", solve, timeout: .seconds(3600))
                    return .solved
                }

                defer {
                    tasks.cancelAll()
                    bridge.channel.close(promise: nil)
                }
                for try await event in tasks where event == .solved { return }
                throw Problem("BuildKit stopped before Solve completed")
            }
        }
    }


    private func tunnel(
        _ inbound: NIOAsyncChannelInboundStream<ByteBuffer>,
        _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        control: Control
    ) async throws {
        var metadata: GRPCCore.Metadata = [:]
        metadata.addString(solve.session, forKey: "x-docker-expose-session-uuid")
        for method in [Transfers.health, Transfers.upload, Transfers.output, Transfers.definition] {
            metadata.addString(
                "/" + method.fullyQualifiedMethod,
                forKey: "x-docker-expose-session-grpc-method"
            )
        }
        let request = StreamingClientRequest<BKChunk>(metadata: metadata) { writer in
            for try await bytes in inbound {
                try await writer.write(.with { $0.data = Data(bytes.readableBytesView) })
            }
        }
        try await control.client.bidirectionalStreaming(
            request: request,
            descriptor: Control.method("Session"),
            serializer: ProtobufSerializer<BKChunk>(),
            deserializer: ProtobufDeserializer<BKChunk>(),
            options: .defaults
        ) { response in
            for try await bytes in response.messages {
                try await outbound.write(ByteBuffer(bytes: bytes.data))
            }
        }
    }
}


extension Transfers: RegistrableRPCService {
    static let definition = MethodDescriptor(
        fullyQualifiedService: "moby.filesync.v1.FileSync",
        method: "DiffCopy"
    )
    static let upload = MethodDescriptor(fullyQualifiedService: "moby.upload.v1.Upload", method: "Pull")
    static let output = MethodDescriptor(
        fullyQualifiedService: "moby.filesync.v1.FileSend",
        method: "DiffCopy"
    )
    static let health = MethodDescriptor(fullyQualifiedService: "grpc.health.v1.Health", method: "Check")


    nonisolated func registerMethods<T: ServerTransport>(with router: inout RPCRouter<T>) {
        router.registerHandler(
            forMethod: Self.definition,
            deserializer: ProtobufDeserializer<BKPacket>(),
            serializer: ProtobufSerializer<BKPacket>()
        ) { request, _ in
            guard Array(request.metadata[stringValues: "dir-name"]) == ["dockerfile"] else {
                throw RPCError(code: .notFound, message: "Unknown input")
            }
            return .init { writer in
                try await Self.sendDefinition(self.dockerfile, request: request, writer: writer)
                return [:]
            }
        }

        router.registerHandler(
            forMethod: Self.health,
            deserializer: ProtobufDeserializer<BKEmpty>(),
            serializer: ProtobufSerializer<BKHealth>()
        ) { request, _ in
            for try await _ in request.messages {}
            return .init { writer in
                try await writer.write(.with { $0.status = 1 })
                return [:]
            }
        }

        router.registerHandler(
            forMethod: Self.upload,
            deserializer: ProtobufDeserializer<BKChunk>(),
            serializer: ProtobufSerializer<BKChunk>()
        ) { request, _ in
            let paths = Array(request.metadata[stringValues: "urlpath"])
            guard paths.count == 1, let input = await self.takeInput(paths[0]) else {
                throw RPCError(code: .notFound, message: "Unknown or consumed build context")
            }
            return .init { writer in
                let file = try FileHandle(forReadingFrom: input)
                defer { try? file.close() }
                while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
                    try Task.checkCancellation()
                    try await writer.write(.with { $0.data = bytes })
                }
                return [:]
            }
        }

        router.registerHandler(
            forMethod: Self.output,
            deserializer: ProtobufDeserializer<BKChunk>(),
            serializer: ProtobufSerializer<BKChunk>()
        ) { request, _ in
            let ids = Array(request.metadata[stringValues: "buildkit-attachable-exporter-id"])
            do {
                try await self.receive(request.messages.map { $0.data }, exporterIDs: ids)
            } catch let error as TransferError {
                switch error {
                case .unexpectedExport:
                    throw RPCError(code: .invalidArgument, message: "Unexpected OCI export")
                case .incompleteExport:
                    throw RPCError(code: .dataLoss, message: "Empty or duplicate OCI export")
                }
            }
            return .init { _ in [:] }
        }
    }


    // Only the Dockerfile uses fsutil. Its single STAT entry always has ID zero.
    private static func sendDefinition(
        _ url: URL,
        request: StreamingServerRequest<BKPacket>,
        writer: RPCWriter<BKPacket>
    ) async throws {
        let file: FileHandle
        do {
            file = try ContextArchive.openFile(url)
        } catch {
            throw RPCError(code: .failedPrecondition, message: "Cannot open staged Dockerfile: \(error)")
        }
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        try await writer.write(
            .with {
                $0.stat.path = url.lastPathComponent
                $0.stat.mode = 0o644
                $0.stat.size = Int64(size)
            }
        )
        try await writer.write(BKPacket())

        var requested = false
        for try await packet in request.messages {
            switch packet.type {
            case .req where packet.id == 0 && !requested:
                requested = true
                while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
                    try await writer.write(
                        .with {
                            $0.type = .data
                            $0.data = bytes
                        }
                    )
                }
                try await writer.write(.with { $0.type = .data })
            case .fin:
                try await writer.write(.with { $0.type = .fin })
                return
            default:
                throw RPCError(code: .invalidArgument, message: "Invalid Dockerfile transfer request")
            }
        }
        throw RPCError(code: .dataLoss, message: "Incomplete Dockerfile transfer")
    }
}
