import Domain
import Foundation
import Testing

@testable import LocalAPI

@Test func localRoundTripAndSingleOwner() async throws {
    let dir = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }

    let listener = try Listener(home: dir)
    #expect(throws: (any Error).self) { _ = try Listener(home: dir) }

    listener.serve { request in Output(code: 7, stdout: request.service, stderr: request.project) }
    defer { listener.close() }

    let output = try await Task.detached {
        try Transport.call(Request(project: "sample", service: "web", command: .status), home: dir)
    }.value

    #expect(output.code == 7)
    #expect(output.stdout == "web")
    #expect(output.stderr == "sample")
}


@Test func anExistingFileAtTheSocketPathIsPreserved() throws {
    let dir = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    let socket = dir.appendingPathComponent("daemon.sock")
    try Data("protect".utf8).write(to: socket)

    #expect(throws: Problem.self) { _ = try Listener(home: dir) }
    #expect(try String(contentsOf: socket, encoding: .utf8) == "protect")
}


@Test func streamedRepliesPreserveBytesAndStatus() async throws {
    let dir = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }

    let listener = try Listener(home: dir)
    listener.serve(
        streaming: { _, channel in
            try? channel.write(Data([0, 1, 255]), false)
            try? channel.write(Data("err".utf8), true)
            return 17
        },
        { _ in Output() }
    )
    defer { listener.close() }

    let request = Request(
        project: "test",
        service: "test",
        command: .execute(["test"], interactive: false, tty: false)
    )
    let result = try await Task.detached {
        var data = Data()
        let code = try Transport.stream(request, home: dir) { chunk, _ in data.append(chunk) }
        return (code, data)
    }.value

    #expect(result.0 == 17)
    #expect(result.1 == Data([0, 1, 255]) + Data("err".utf8))
}


@Test func delayedReaderObservesDisconnectEvenWhenInputIsFull() async throws {
    var fds: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let server = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
    let client = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)

    let (observed, result) = AsyncStream<Int>.makeStream()
    let request = Request(
        project: "lab",
        service: "one",
        command: .execute(["cat"], interactive: true, tty: false)
    )

    try startSession(request, file: server) { _, session in
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !session.disconnected && ContinuousClock.now < limit { await Task.yield() }

        var count = 0
        await session.consume { event in
            if case .disconnected = event { count += 1 }
        }

        result.yield(count)
        result.finish()
        return 0
    }

    for _ in 0..<257 { try Frame.write(SessionInput.bytes(Data([1])), to: client) }
    shutdown(client.fileDescriptor, SHUT_WR)

    for await disconnects in observed { #expect(disconnects == 1) }
}
