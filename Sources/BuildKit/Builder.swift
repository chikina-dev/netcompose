import Domain
import Foundation
import Images

public protocol BuilderEndpoint: Sendable {
    func withConnection(_ body: @escaping @Sendable (URL) async throws -> Void) async throws
}


public struct BuildKitBuilder: Builder {
    typealias Run = @Sendable (URL, BuildSession) async throws -> Void

    private let endpoint: any BuilderEndpoint
    private let run: Run

    public init(endpoint: any BuilderEndpoint) {
        self.init(endpoint: endpoint) { socket, session in
            try await session.run(at: socket)
        }
    }

    init(endpoint: any BuilderEndpoint, run: @escaping Run) {
        self.endpoint = endpoint
        self.run = run
    }


    public func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws {
        let staging = try privateDirectory(in: archive.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: staging) }

        let output = staging.appendingPathComponent("result.tar")
        let diagnostics = BuildDiagnostics(arguments: recipe.args)
        do {
            try await endpoint.withConnection { socket in
                let transfers = try ContextArchive(recipe).snapshot(in: staging, output: output)
                let session = BuildSession(
                    solve: BKSolve(recipe, noCache: noCache, inputID: transfers.inputID),
                    transfers: transfers,
                    diagnostics: diagnostics
                )
                try await run(socket, session)
                guard await transfers.export == .complete else {
                    throw Problem("BuildKit did not return one complete OCI image")
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw diagnostics.failure(error)
        }

        try Task.checkCancellation()
        try FileManager.default.moveItem(at: output, to: archive)
    }
}
