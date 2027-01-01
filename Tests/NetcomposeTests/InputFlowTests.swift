import Domain
import Foundation
import Session
import Testing

@testable import LocalAPI

@Suite(.timeLimit(.minutes(1)))
struct InputFlowTests {
    @Test func demandReplenishesExactlyOneSlotAndEOFKeepsBufferedBytes() async throws {
        let grants = AsyncStream<Int>.makeStream()
        let stream = SessionStdin { grants.continuation.yield($0) }
        let io = SessionIO(stdin: stream) { _, _ in }
        defer { io.disconnect() }
        var credits = grants.stream.makeAsyncIterator()
        #expect(!io.receive(.bytes(Data([1]))))

        let input = io.standardInput()
        let first = Task { await input.first(where: { _ in true }) }
        #expect(await credits.next() == SessionStdin.window)
        #expect(!io.receive(.bytes(Data())))
        #expect(!io.receive(.bytes(Data(count: SessionStdin.frameSize + 1))))
        for index in 0..<SessionStdin.window {
            #expect(io.receive(.bytes(Data([UInt8(index)]))))
        }
        #expect(await first.value == Data([0]))
        #expect(!io.receive(.bytes(Data([99]))))

        var reader = input.makeAsyncIterator()
        #expect(await reader.next() == Data([1]))
        #expect(await credits.next() == 1)
        #expect(io.receive(.bytes(Data([42]))))
        #expect(!io.receive(.bytes(Data([43]))))
        #expect(io.receive(.eof))
        #expect(!io.receive(.bytes(Data([44]))))
        for index in 2..<SessionStdin.window {
            #expect(await reader.next() == Data([UInt8(index)]))
        }
        #expect(await reader.next() == Data([42]))
        #expect(await reader.next() == nil)
        grants.continuation.finish()
        #expect(await credits.next() == nil)
        #expect(!io.disconnected)
    }


    @Test func fullWindowDoesNotBlockResizeOrDisconnect() async throws {
        let grants = AsyncStream<Int>.makeStream()
        let stream = SessionStdin { grants.continuation.yield($0) }
        let io = SessionIO(stdin: stream) { _, _ in }
        let input = io.standardInput()
        let first = Task { await input.first(where: { _ in true }) }
        var credits = grants.stream.makeAsyncIterator()
        let slots = try #require(await credits.next())
        for _ in 0..<slots {
            #expect(io.receive(.bytes(Data(count: SessionStdin.frameSize))))
        }
        #expect(await first.value?.count == SessionStdin.frameSize)
        for width: UInt16 in 1...500 {
            #expect(io.receive(.resize(width, 42)))
        }

        let resized = AsyncStream<UInt16>.makeStream()
        let controls = Task {
            var disconnects = 0
            await io.consumeControl { event in
                switch event {
                case .resize(let width, _): resized.continuation.yield(width)
                case .disconnected: disconnects += 1
                }
            }
            return disconnects
        }
        var sizes = resized.stream.makeAsyncIterator()
        #expect(await sizes.next() == 500)
        io.disconnect()
        #expect(await controls.value == 1)
        #expect(await input.first(where: { _ in true }) == nil)
    }


    @Test func disconnectUnblocksAnEmptyInputStream() async {
        let grants = AsyncStream<Int>.makeStream()
        let io = SessionIO(stdin: SessionStdin { grants.continuation.yield($0) }) { _, _ in }
        let reader = Task { await io.standardInput().first(where: { _ in true }) }
        var credits = grants.stream.makeAsyncIterator()
        #expect(await credits.next() == SessionStdin.window)
        io.disconnect()
        #expect(await reader.value == nil)
    }


    @Test func failedCreditWriteClosesBothDirections() async {
        let io = SessionIO(stdin: SessionStdin { _ in throw POSIXError(.EPIPE) }) { _, _ in }
        #expect(await io.standardInput().first(where: { _ in true }) == nil)
        #expect(io.disconnected)
    }
}
