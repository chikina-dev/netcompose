import Domain
import Foundation
import Orchestrator

/// Follow the same storage through stop/start. A new container with the
/// same service name has a different identity and is never ours to stop.
struct LogSession: Sendable {
    private struct Reader: Sendable {
        let controller: Controller
        let opened: ContainerStatus
        let out: FileHandle
        let err: FileHandle

        func drain(to io: SessionIO, prefix: Bool) throws {
            for (file, isError) in [(out, false), (err, true)] {
                while !io.disconnected, let chunk = try file.read(upToCount: 32768), !chunk.isEmpty {
                    if prefix { try io.write(Data("\(opened.service) | ".utf8), isError) }
                    try io.write(chunk, isError)
                }
            }
        }
    }


    private let readers: [Reader]

    var identities: [String: UUID] {
        Dictionary(uniqueKeysWithValues: readers.map { ($0.opened.service, $0.opened.identity) })
    }

    init(workspace: Workspace, services: [String], matching: [String: UUID]?) async throws {
        var opened = [Reader]()

        for controller in await workspace.targets(services) {
            guard await controller.state != .absent else { continue }
            let (status, out, err) = try await controller.openLogs()

            if let matching, matching[status.service] != status.identity {
                throw Problem("Container changed before log attachment: \(status.service)")
            }

            opened.append(Reader(controller: controller, opened: status, out: out, err: err))
        }

        guard !opened.isEmpty, Set(services).isSubset(of: Set(opened.map { $0.opened.service })) else {
            throw Problem("No such service or empty project")
        }

        readers = opened
    }


    func send(to io: SessionIO, follow: Bool) async throws {
        var tailing = false

        while !io.disconnected {
            var live = false

            for reader in readers {
                let status = await reader.controller.status
                guard status.identity == reader.opened.identity else { continue }

                if [.running, .starting, .stopping].contains(status.state) { live = true }
                try reader.drain(to: io, prefix: readers.count > 1)
            }

            if !follow || (!live && tailing) { return }
            tailing = !live
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
