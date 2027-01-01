import Domain
import Foundation
import Testing

@testable import BuildKit

struct BuildKitTransferTests {
    @Test(arguments: ExportState.allCases, ExportState.Event.allCases)
    func exportTransitions(state: ExportState, event: ExportState.Event) throws {
        let transitions: [ExportState: [ExportState.Event: ExportState]] = [
            .pending: [.begin: .receiving, .finish: .failed, .fail: .failed],
            .receiving: [.begin: .failed, .finish: .complete, .fail: .failed],
            .complete: [.begin: .failed, .finish: .failed, .fail: .failed],
            .failed: [.begin: .failed, .finish: .failed, .fail: .failed],
        ]
        let expected = try #require(transitions[state]?[event])
        #expect(state.after(event) == expected)
    }

    @Test func uploadIDsArePrivateAndSingleUse() async {
        let path = URL(fileURLWithPath: "/unused")
        let transfers = Transfers(input: path, output: path, dockerfile: path)
        let key = "/" + transfers.inputID

        #expect(await transfers.takeInput("/unexpected") == nil)
        #expect(await transfers.takeInput(key) == path)
        #expect(await transfers.takeInput(key) == nil)
    }


    @Test(arguments: [["1"], ["0", "0"]])
    func rejectsUnknownOrAmbiguousExporter(ids: [String]) async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let transfers = Transfers(input: output, output: output, dockerfile: output)

        await #expect(throws: TransferError.unexpectedExport) {
            try await transfers.receive(chunks("first"), exporterIDs: ids)
        }
        #expect(await transfers.export == .failed)
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func interruptedStreamCannotBeRetriedInTheSameSession() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let transfers = Transfers(input: output, output: output, dockerfile: output)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data("partial".utf8))
            continuation.finish(throwing: Problem("stream lost"))
        }

        await #expect(throws: Problem.self) { try await transfers.receive(stream, exporterIDs: []) }
        #expect(await transfers.export == .failed)
        await #expect(throws: TransferError.unexpectedExport) {
            try await transfers.receive(chunks("retry"), exporterIDs: [])
        }
        #expect(try Data(contentsOf: output) == Data("partial".utf8))
    }

    @Test func duplicateDuringTransferInvalidatesBothStreams() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let transfers = Transfers(input: output, output: output, dockerfile: output)

        let first = chunks("payload").map { bytes in
            #expect(await transfers.export == .receiving)
            await #expect(throws: TransferError.unexpectedExport) {
                try await transfers.receive(chunks("duplicate"), exporterIDs: [])
            }
            return bytes
        }

        await #expect(throws: TransferError.incompleteExport) {
            try await transfers.receive(first, exporterIDs: [])
        }
        #expect(await transfers.export == .failed)
    }


    enum Delivery: CaseIterable, Sendable {
        case missing, empty, valid, duplicate

        func send(to transfers: Transfers) async throws {
            switch self {
            case .missing:
                return
            case .empty:
                await #expect(throws: TransferError.incompleteExport) {
                    try await transfers.receive(chunks(""), exporterIDs: [])
                }
            case .valid, .duplicate:
                try await transfers.receive(chunks("first", "second"), exporterIDs: ["0"])
                #expect(await transfers.export == .complete)
                if self == .duplicate {
                    await #expect(throws: TransferError.unexpectedExport) {
                        try await transfers.receive(chunks("duplicate"), exporterIDs: [])
                    }
                }
            }
        }
    }

    enum Solve: CaseIterable, Sendable {
        case success, failure, cancelled

        func finish() throws {
            switch self {
            case .success: return
            case .failure: throw Problem("Solve failed")
            case .cancelled: throw CancellationError()
            }
        }
    }

    @Test(arguments: Delivery.allCases, Solve.allCases)
    func publishesOnlyAfterSolveAndTransferSucceed(delivery: Delivery, solve: Solve) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }

        let context = root.appendingPathComponent("src")
        let dockerfile = context.appendingPathComponent("Dockerfile")
        let archive = root.appendingPathComponent("image.tar")
        try manager.createDirectory(at: context, withIntermediateDirectories: true)
        try Data("FROM scratch".utf8).write(to: dockerfile)
        let recipe = BuildRecipe(context: context.path, dockerfile: dockerfile.path)

        let builder = BuildKitBuilder(endpoint: LocalEndpoint()) { _, session in
            try await delivery.send(to: session.transfers)
            #expect(!FileManager.default.fileExists(atPath: archive.path))
            try solve.finish()
        }

        let publishes = delivery == .valid && solve == .success
        if publishes {
            try await builder.export(recipe, noCache: false, to: archive)
            #expect(try Data(contentsOf: archive) == Data("firstsecond".utf8))
        } else if solve == .cancelled {
            await #expect(throws: CancellationError.self) {
                try await builder.export(recipe, noCache: false, to: archive)
            }
        } else {
            await #expect(throws: Problem.self) {
                try await builder.export(recipe, noCache: false, to: archive)
            }
        }

        let contents = try manager.contentsOfDirectory(atPath: root.path).sorted()
        #expect(contents == (publishes ? ["image.tar", "src"] : ["src"]))
    }
}


private struct LocalEndpoint: BuilderEndpoint {
    func withConnection(_ body: @escaping @Sendable (URL) async throws -> Void) async throws {
        try await body(URL(fileURLWithPath: "/unused"))
    }
}

private func chunks(_ parts: String...) -> AsyncStream<Data> {
    AsyncStream { stream in
        for part in parts { stream.yield(Data(part.utf8)) }
        stream.finish()
    }
}
