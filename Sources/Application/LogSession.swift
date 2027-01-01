import Domain
import Foundation
import Orchestrator
import Session

/// Follow the same storage through stop/start. A new container with the
/// same service name has a different identity and is never ours to stop.
struct LogSession: Sendable {
    private struct Reader: Sendable {
        let controller: LogSource
        let opened: ContainerStatus
        let out: FileHandle
        let err: FileHandle

        func snapshot() throws -> [LogSlice] {
            try [LogSlice(out, reader: self, isError: false), LogSlice(err, reader: self, isError: true)]
        }
    }


    /// Freeze each stream's end before writing to a potentially slow client.
    private struct LogSlice {
        let reader: Reader
        let file: FileHandle
        let isError: Bool
        let count: Int

        init(_ file: FileHandle, reader: Reader, isError: Bool) throws {
            self.reader = reader
            self.file = file
            self.isError = isError

            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0 else { throw Problem("Cannot inspect log") }
            count = max(0, Int(info.st_size) - Int(try file.offset()))
        }

        func send(to io: SessionIO, prefix: Bool) async throws {
            var remaining = count
            while remaining > 0 && !io.disconnected {
                guard
                    let chunk = try await reader.controller.readLogs(
                        file,
                        identity: reader.opened.identity,
                        upToCount: remaining
                    ), !chunk.isEmpty
                else { break }
                if prefix { try io.write(Data("\(reader.opened.service) | ".utf8), isError) }
                try io.write(chunk, isError)
                remaining -= chunk.count
            }
        }
    }


    private let readers: [Reader]

    var identities: [String: UUID] {
        Dictionary(uniqueKeysWithValues: readers.map { ($0.opened.service, $0.opened.identity) })
    }

    init(_ selection: LogSelection) async throws {
        var opened = [Reader]()

        for controller in await selection.sources() {
            guard await controller.state != .absent else { continue }
            let (status, out, err) = try await controller.openLogs()

            if let matching = selection.matching, matching[status.service] != status.identity {
                throw Problem("Container changed before log attachment: \(status.service)")
            }

            opened.append(Reader(controller: controller, opened: status, out: out, err: err))
        }

        guard !opened.isEmpty, Set(selection.services).isSubset(of: Set(opened.map { $0.opened.service }))
        else {
            throw Problem("No such service or empty project")
        }

        readers = opened
    }


    enum Delivery { case complete, disconnected }

    @discardableResult
    func send(to io: SessionIO, follow: Bool) async throws -> Delivery {
        while !io.disconnected {
            var slices = [LogSlice]()
            for reader in readers { slices += try reader.snapshot() }
            for slice in slices {
                try await slice.send(to: io, prefix: readers.count > 1)
            }

            if !follow { return io.disconnected ? .disconnected : .complete }
            if try await reachedEnd(io) { return .complete }
            try await Task.sleep(for: .milliseconds(100))
        }
        return .disconnected
    }

    private func reachedEnd(_ io: SessionIO) async throws -> Bool {
        for reader in readers where await reader.controller.status.followsLogs { return false }
        // A retired reader has lost the right to consume its open file.
        // Unlinked bytes on that descriptor cannot delay a live sibling.
        var active = [Reader]()
        for reader in readers where await reader.controller.state != .absent { active.append(reader) }
        let finalReaders = active
        // Only the final offset check and the terminal event share the
        // launch slots. A blocked client never holds a VM's mutation permit.
        return try await LogSource.canFinishFollowing(readers.map(\.controller)) {
            for reader in finalReaders {
                if try reader.snapshot().contains(where: { $0.count > 0 }) { return false }
            }
            io.finishAttachment(.completed)
            return true
        }
    }
}
