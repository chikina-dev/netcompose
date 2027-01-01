import Application
import Darwin
import Domain
import Foundation
@_spi(DaemonHost) import Lifecycle
import NetcomposeDaemon
import Session
import Testing

@testable import LocalAPI
@testable import Orchestrator
@testable import Persistence
@testable import ServiceManager

// The real CLI blocks in a different process. A synchronous socket read on a
// Swift worker can starve the in-process daemon, even inside Task.detached.
func withBlockingClient<Value: Sendable>(
    _ body: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result(catching: body)) }
    }
}

@Test func shutdownReceiptIsScopedToOneLockOwner() throws {
    let home = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let path = home.appendingPathComponent("daemon.lock")
    for pending in [true, false] {
        let listener = try Listener(home: home)
        #expect(try Data(contentsOf: path).isEmpty)
        #expect(throws: Problem.self) { try listener.completeShutdown(pending: pending) }
        listener.close()
        try listener.completeShutdown(pending: pending)
        #expect(try String(contentsOf: path, encoding: .utf8) == (pending ? "pending" : "stopped"))
    }
}

@Test func systemShutdownExcludesAnotherManagerAndListener() throws {
    let trial = try Evidence.Trial(["boundary/executed/system/stopExclusive"])
    let home = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }

    try FileManager.default.createDirectory(
        at: home,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    for pending in [false, true] {
        do {
            let control = try ServiceTransition(home: home)
            try withExtendedLifetime(control) {
                let old = try Listener(home: home)
                old.close()
                try old.completeShutdown(pending: pending)

                try withExtendedLifetime(old) {
                    try #require(throws: Problem.self) {
                        try control.finishShutdown(until: .now) { _ in
                            Issue.record("Listener still owns the home")
                        }
                    }
                    try #require(throws: Problem.self) { try ServiceTransition(home: home) }
                }
            }

            try control.finishShutdown(until: .now + .seconds(1)) { owner in
                try #require(throws: Problem.self) { try ServiceTransition(home: home) }
                try #require(throws: Problem.self) { try Listener(home: home) }
                try #require(try owner.receipt() == (pending ? "pending" : "stopped"))
            }
        }

        let next = try Listener(home: home)
        try #require(try Data(contentsOf: home.appendingPathComponent("daemon.lock")).isEmpty)
        next.close()
    }
    try trial.finish(.passed)
}


@Test func localRoundTripAndSingleOwner() async throws {
    let dir = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }

    let listener = try Listener(home: dir)
    #expect(throws: (any Error).self) { _ = try Listener(home: dir) }

    #expect(throws: Problem.self) {
        try Transport.call(Request(project: "early", service: "", command: .status), home: dir)
    }

    try listener.serve { request in Output(code: 7, stdout: request.service, stderr: request.project) }
    defer { listener.close() }

    let output = try await withBlockingClient {
        try Transport.call(Request(project: "sample", service: "web", command: .status), home: dir)
    }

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
    try listener.serve(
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
    let result = try await withBlockingClient {
        var data = Data()
        let code = try Transport.stream(request, home: dir) { chunk, _ in data.append(chunk) }
        return (code, data)
    }

    #expect(result.0 == 17)
    #expect(result.1 == Data([0, 1, 255]) + Data("err".utf8))
}


/// A surviving listener can receive a complete request just before a writer dies.
/// Exercise both sides of peer verification with the default signal disposition.
@Test(arguments: [false, true])
func disconnectCannotKillReplyWriter(verifiedFirst: Bool) async throws {
    let trial = try Evidence.Trial(["boundary/executed/reply/disconnect/verified=\(verifiedFirst)"])
    try await #require(processExitsWith: .success) { [verifiedFirst = verifiedFirst as Bool] in
        signal(SIGPIPE, SIG_DFL)
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { _exit(2) }
        let server = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let client = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        if verifiedFirst { try verifyPeer(pair[0]) }
        try Frame.write("request", to: client)
        try client.close()
        if !verifiedFirst {
            do { try verifyPeer(pair[0]) } catch { return }
        }
        guard try Frame.read(String.self, from: server) == "request" else { _exit(3) }
        do { try Frame.write("response", to: server) } catch { return }
        _exit(4)
    }
    try trial.finish(.passed)
}


@Test func delayedReaderObservesDisconnectEvenWhenInputIsFull() async throws {
    var fds: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    try verifyPeer(fds[0])
    try verifyPeer(fds[1])
    let server = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
    let client = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)

    let (observed, result) = AsyncStream<Int>.makeStream()
    let request = Request(
        project: "lab",
        service: "one",
        command: .execute(["cat"], interactive: true, tty: false)
    )

    try startSession(request, file: server) { _, session in
        var input = session.standardInput().makeAsyncIterator()
        _ = await input.next()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !session.disconnected && ContinuousClock.now < limit { await Task.yield() }

        var count = 0
        await session.consumeControl { event in
            if case .disconnected = event { count += 1 }
        }

        result.yield(count)
        result.finish()
        return 0
    }

    let credits = try await withBlockingClient {
        guard case .inputCredit(let slots) = try Frame.read(Packet.self, from: client) else {
            throw Problem("Expected initial stdin credits")
        }
        for _ in 0..<slots { try Frame.write(SessionInput.bytes(Data([1])), to: client) }
        shutdown(client.fileDescriptor, SHUT_WR)
        return slots
    }
    #expect(credits == SessionStdin.window)

    for await disconnects in observed { #expect(disconnects == 1) }
}


@Test func deadlineCoversBlockedInput() throws {
    let reader = Process()
    let pipe = Pipe()
    reader.executableURL = URL(fileURLWithPath: "/bin/sleep")
    reader.arguments = ["10"]
    reader.standardInput = pipe
    try reader.run()

    let started = ContinuousClock.now
    do {
        try waitForExit(
            reader,
            timeout: 0.25,
            stdin: pipe.fileHandleForWriting,
            input: Data(count: 512 * 1024)
        )
        Issue.record("Expected a timeout")
    } catch let error as Problem {
        #expect(error.description.contains("Timed out writing stdin"))
    }
    #expect(!reader.isRunning)
    #expect(ContinuousClock.now - started < .seconds(3))
}


extension RecoveryContractTests {
    @Test func listenerRoutesThroughAdmissionAndPreparedStorage() async throws {
        let trial = try Evidence.Trial(["boundary/executed/application -> listener and lifecycle"])
        let root = URL(fileURLWithPath: "/private/tmp/nc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let listener = try Listener(home: root)
        defer { listener.close() }

        let runtime = FakeRuntime()
        let prepared = try ServiceHome(root).prepare()
        let catalog = try await makeCatalog(in: root)
        let launches = LaunchScope.forDaemon()
        let daemon = Daemon(
            home: prepared,
            imageDelivery: ImageDelivery(home: prepared, catalog: catalog, launches: launches),
            clients: RequestHandling.delivery(),
            interfaces: { _, _, _ in throw Problem("Unexpected interface query") },
            runtime: runtime,
            catalog: catalog,
            launches: launches
        )
        try await daemon.restore()
        try RequestHandling.serve(daemon.endpoint, on: listener, build: "fixture")

        var launch = Request(project: "demo", service: "app", command: .lifecycle(.up, offline))
        let incompatible = try await withBlockingClient { [launch] in try Transport.call(launch, home: root) }
        try #require(incompatible.code != 0)
        try #require(await runtime.launchRequests == 0)
        launch.build = "fixture"
        await runtime.pauseNextLaunch()
        let receipts = AsyncStream<UUID>.makeStream()
        let response = Task { [launch] in
            defer { receipts.continuation.finish() }
            return try await withBlockingClient {
                try Transport.call(launch, home: root) { receipts.continuation.yield($0) }
            }
        }
        var events = receipts.stream.makeAsyncIterator()
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            receipts.continuation.finish()
        }
        defer { deadline.cancel() }
        do {
            let id = try #require(await events.next())
            try await runtime.waitForLaunch()
            let storage = LocalStorage(home: root)
            let spec = try #require(try storage.pendingRequest(id))
            let files = try ContainerFiles(home: root, project: "demo", service: "app")
            let transaction = try #require(try files.pendingOperation()?.change.id)
            let current = try files.candidate(transaction)
            try #require(current.intent.operation == id)
            try #require(spec.targets.keys.sorted() == ["app"])
            try #require(current.decision == .open)
            var lookup = Request(observing: id)
            lookup.build = "fixture"
            let pending = try await withBlockingClient { [lookup] in try Transport.call(lookup, home: root) }
            try #require(pending.code == 2)
            await runtime.resumeLaunch()
            let done = try await response.value
            try #require(done.operationID == id)
            let final = try await withBlockingClient { [lookup] in try Transport.call(lookup, home: root) }
            try #require(final.code == 0)
            try #require(await events.next() == nil)
        } catch {
            await runtime.resumeLaunch()
            throw error
        }
        let result = try await response.value
        try #require(result.code == 0, "\(result.stderr)")
        try #require(result.identities?["app"] != nil)
        try #require(await runtime.launchRequests == 1)
        listener.close()
        try await daemon.shutdown()
        try trial.finish(.passed)
    }
}
