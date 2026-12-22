import Containerization
import Domain
import Foundation
import Networking

/// Each VM receives a dedicated, read-only file. A bind mount follows its inode,
/// so changes must be written in place rather than by replacing the file.
final class HostsFile: Sendable {
    let owner: Owner
    let links: [Link]
    let mount: Mount

    private let folder: URL
    private let handle: FileHandle

    init?(directory: URL, links: [BoundLink]) throws {
        guard let first = links.first else { return nil }
        owner = first.owner
        self.links = links.map(\.link)

        let folder = directory.appendingPathComponent(".hosts-\(UUID())")
        let file = folder.appendingPathComponent("hosts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        do {
            try Data(Hosts.default.hostsFile.utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            handle = try FileHandle(forWritingTo: file)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }

        self.folder = folder
        mount = .share(source: file.path, destination: "/etc/hosts", options: ["ro"])
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func write(_ records: [String: String]) throws {
        var hosts = Hosts.default
        for (name, address) in records.sorted(by: { $0.key < $1.key }) {
            hosts.entries.append(.init(ipAddress: address, hostnames: [name]))
        }

        let bytes = Data(hosts.hostsFile.utf8)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: bytes)
        try handle.truncate(atOffset: UInt64(bytes.count))
    }
}


actor ServiceDirectory {
    private var files = [Owner: HostsFile]()
    private var names = ServiceNames()

    func join(_ file: HostsFile) throws {
        guard files[file.owner] == nil else { throw Problem("Service already active: \(file.owner.service)") }

        var updated = names
        updated.register(file.owner, links: file.links)
        try file.write(updated.addresses(for: file.owner))

        try publish(updated)
        files[file.owner] = file
    }

    func leave(_ file: HostsFile) throws {
        guard files[file.owner] === file else { return }

        var updated = names
        updated.remove(file.owner)
        try publish(updated, excluding: file.owner)
        files.removeValue(forKey: file.owner)
    }

    private func publish(_ updated: ServiceNames, excluding removed: Owner? = nil) throws {
        var changed = [HostsFile]()
        do {
            for (owner, file) in files where owner != removed {
                let records = updated.addresses(for: owner)
                guard records != names.addresses(for: owner) else { continue }
                changed.append(file)
                try file.write(records)
            }
            names = updated
        } catch {
            for file in changed { try? file.write(names.addresses(for: file.owner)) }
            throw error
        }
    }
}
