import Foundation

enum ExportState: CaseIterable, Sendable {
    case pending, receiving, complete, failed

    enum Event: CaseIterable { case begin, finish, fail }

    func after(_ event: Event) -> Self {
        switch (self, event) {
        case (.pending, .begin): .receiving
        case (.receiving, .finish): .complete
        default: .failed
        }
    }
}


enum TransferError: Error {
    case unexpectedExport
    case incompleteExport
}


actor Transfers {
    nonisolated let inputID = UUID().uuidString.lowercased()
    nonisolated let dockerfile: URL

    private var source: URL?
    private let destination: URL
    private(set) var export = ExportState.pending

    init(input: URL, output: URL, dockerfile: URL) {
        source = input
        destination = output
        self.dockerfile = dockerfile
    }

    func takeInput(_ path: String) -> URL? {
        guard path == "/" + inputID else { return nil }
        defer { source = nil }
        return source
    }


    func receive<Chunks: AsyncSequence & Sendable>(
        _ chunks: Chunks,
        exporterIDs: [String]
    ) async throws where Chunks.Element == Data {
        let expected = exporterIDs.isEmpty || exporterIDs == ["0"]
        export = export.after(expected ? .begin : .fail)
        guard export == .receiving else { throw TransferError.unexpectedExport }

        do {
            let written = try await Self.write(chunks, to: destination)
            try Task.checkCancellation()
            export = export.after(written ? .finish : .fail)
        } catch {
            export = export.after(.fail)
            throw error
        }
        guard export == .complete else { throw TransferError.incompleteExport }
    }

    private static func write<Chunks: AsyncSequence>(
        _ chunks: Chunks,
        to file: URL
    ) async throws -> Bool where Chunks.Element == Data {
        try Data().write(to: file, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file)
        var written = false

        for try await chunk in chunks where !chunk.isEmpty {
            try Task.checkCancellation()
            try handle.write(contentsOf: chunk)
            written = true
        }
        try handle.close()
        return written
    }
}


func privateDirectory(in parent: URL) throws -> URL {
    let folder = parent.appendingPathComponent("bk-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(
        at: folder,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    return folder
}
