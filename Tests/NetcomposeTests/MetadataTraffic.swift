import Domain
import Foundation
import Synchronization
import Testing

@testable import Persistence

/// Keep two short write transactions competing with a real lifecycle operation.
/// Neither writer waits for the operation while it holds SQLite's write lock.
final class MetadataTraffic: Sendable {
    private let stopped = Mutex(false)
    private let failure = Mutex<(any Error)?>(nil)
    private let writers = DispatchGroup()
    private let ready = AsyncThrowingStream<Void, Error>.makeStream()

    static func during<T>(
        in home: URL,
        _ operation: () async throws -> T
    ) async throws -> T {
        let traffic = MetadataTraffic()
        let result: T
        do {
            try await traffic.start(Database(home: home))
            result = try await operation()
        } catch {
            await traffic.finish()
            throw error
        }
        await traffic.finish()
        if let error = traffic.failure.withLock({ $0 }) { throw error }
        return result
    }

    private func start(_ database: Database) async throws {
        for _ in 0..<2 {
            DispatchQueue.global().async(group: writers) { [self] in
                var first = true
                do {
                    while !stopped.withLock({ $0 }) {
                        try database.update { rows in
                            _ = try rows.select("SELECT count(*) FROM records")
                            if first {
                                first = false
                                ready.continuation.yield(())
                            }
                            Thread.sleep(forTimeInterval: 0.0125)
                        }
                    }
                } catch {
                    failure.withLock { $0 = error }
                    ready.continuation.finish(throwing: error)
                }
            }
        }
        var iterator = ready.stream.makeAsyncIterator()
        for _ in 0..<2 {
            guard try await iterator.next() != nil else { throw Problem("Writer did not start") }
        }
    }

    private func finish() async {
        stopped.withLock { $0 = true }
        await withCheckedContinuation { done in
            writers.notify(queue: .global()) { done.resume() }
        }
        ready.continuation.finish()
    }
}


@Test func queuedWritersDoNotBlockReadersOrAnotherHome() throws {
    let trial = try Evidence.Trial(["boundary/executed/metadata/writerScope"])
    let manager = FileManager.default
    let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: parent) }

    let first = Database(home: parent.appendingPathComponent("first"))
    let second = Database(home: parent.appendingPathComponent("second"))
    let alias = parent.appendingPathComponent("alias")
    let key = Key<Int>("writer-scope", "value")
    try first.update { try $0.put(key, 1) }
    try manager.createSymbolicLink(at: alias, withDestinationURL: first.home)

    // Start the reader before opening the write transaction. Waiting for
    // global queue capacity would measure unrelated tests' scheduling time.
    let ready = DispatchSemaphore(value: 0)
    let read = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let failure = Mutex<(any Error)?>(nil)
    Thread.detachNewThread {
        ready.signal()
        read.wait()
        defer { finished.signal() }
        do {
            let value = try first.read { try $0.get(key) }
            try second.update { try $0.put(key, value) }
        } catch { failure.withLock { $0 = error } }
    }
    ready.wait()
    defer { read.signal() }
    try first.update { rows in
        try rows.put(key, 2)
        let error = try #require(throws: Problem.self) {
            try Database(home: alias).update { _ in Issue.record("Nested write admitted") }
        }
        try #require(error.description == "Nested metadata write")

        read.signal()
        try #require(finished.wait(timeout: .now() + 5) == .success)
    }
    if let error = failure.withLock({ $0 }) { throw error }
    try #require(try second.read { try $0.get(key) } == 1)
    try #require(try first.read { try $0.get(key) } == 2)
    try trial.finish(.passed)
}
