import Containerization
import Domain
import Foundation
import Lifecycle
@_spi(NetworkDriver) import NetworkAPI

/// Each VM has its own /run. vminitd writes the guest inode that the
/// container sees through a read-only bind mount.
actor HostsFile {
    static let mount = Mount.any(
        type: "bind",
        source: "/run/netcompose-hosts",
        destination: "/etc/hosts",
        options: ["bind", "ro"]
    )

    nonisolated let binding: NetworkBinding
    private let write: @Sendable ([String: String]) async throws -> Void
    private var sequence: UInt64?
    private var writing: Task<Void, Error>?
    private var applied: [String: String]?

    init(binding: NetworkBinding, container: LinuxContainer) {
        self.init(binding: binding) { records in
            try await Self.write(records, to: container)
        }
    }

    init(binding: NetworkBinding, write: @escaping @Sendable ([String: String]) async throws -> Void) {
        self.binding = binding
        self.write = write
    }

    fileprivate func update(_ delivery: ServiceDirectory.Delivery) async throws -> Bool {
        guard delivery.recipient === self else { throw Problem("Guest hosts recipient changed") }
        let next = delivery.sequence
        let records = delivery.records
        if let sequence {
            if sequence > next { return false }
            if sequence == next, let writing {
                try await writing.value
                return self.sequence == next && applied == records
            }
        }
        sequence = next
        let previous = writing
        let task = Task {
            _ = await previous?.result
            if applied == records { return }
            applied = nil
            try await write(records)
            applied = records
        }
        writing = task
        defer { if sequence == next { writing = nil } }
        try await task.value
        return sequence == next && applied == records
    }

    /// A newer directory update can overtake the reply to activate. The
    /// VM may mount this file only once the winning writer has completed.
    func requireInstalled() async throws {
        while let revision = sequence {
            try await writing?.value
            guard revision == sequence else { continue }
            if applied != nil { return }
            break
        }
        throw Problem("Guest hosts file not installed")
    }

    private static func write(_ records: [String: String], to container: LinuxContainer) async throws {
        var hosts = Hosts.default
        for (name, address) in records.sorted(by: { $0.key < $1.key }) {
            hosts.entries.append(.init(ipAddress: address, hostnames: [name]))
        }
        let content = Data(hosts.hostsFile.utf8)
        try await container.withVirtualMachineInstance { vm in
            let agent = try await vm.dialAgent()
            do {
                guard let initd = agent as? Vminitd else { throw Problem("Missing VM file transfer agent") }
                let listener = try vm.listen(UInt32.random(in: 1_000_000...2_000_000_000))
                defer { try? listener.finish() }

                async let sending: Void = Self.send(content, on: listener)
                try await initd.copy(
                    direction: .copyIn,
                    root: "/run",
                    path: "/netcompose-hosts",
                    vsockPort: listener.port,
                    mode: 0o644
                )
                try await sending
            } catch {
                try? await agent.close()
                throw error
            }
            try await agent.close()
        }
    }

    private static func send(_ content: Data, on listener: VsockListener) async throws {
        guard let socket = await listener.first(where: { _ in true }) else {
            throw Problem("Guest did not connect for hosts update")
        }
        defer { try? socket.close() }
        try listener.finish()
        try socket.write(contentsOf: content)
    }
}


actor ServiceDirectory: GuestNames {
    /// Replies to activate and detach carry directory bindings, even when
    /// they omit the lease inventory included in a full inspection.
    fileprivate struct Delivery: Sendable {
        let id = UUID()
        let recipient: HostsFile
        let sequence: UInt64
        let records: [String: String]

        init?(_ snapshot: NetworkSnapshot, to file: HostsFile) {
            let binding = file.binding
            let owner = binding.lease.owner
            guard snapshot.instance == binding.lease.instance,
                snapshot.bindings[owner] == binding,
                let records = snapshot.names[owner]
            else { return nil }

            recipient = file
            sequence = snapshot.sequence
            self.records = records
        }
    }

    private struct Entry {
        let file: HostsFile
        var sequence: UInt64?
        var pending: UUID?

        mutating func begin(_ snapshot: NetworkSnapshot, to recipient: HostsFile) -> Delivery? {
            guard file === recipient, let delivery = Delivery(snapshot, to: file) else { return nil }
            if let sequence, delivery.sequence < sequence { return nil }
            sequence = delivery.sequence
            pending = delivery.id
            return delivery
        }
    }

    private var entries = [Owner: Entry]()
    private let networks: any NetworkService

    init(_ networks: any NetworkService) { self.networks = networks }

    var pending: [Owner: UUID] {
        entries.compactMapValues { entry in entry.pending == nil ? nil : entry.file.binding.id }
    }

    func join(_ file: HostsFile) async throws {
        let owner = file.binding.lease.owner
        guard entries[owner] == nil else { throw Problem("Service already active: \(owner.service)") }
        entries[owner] = Entry(file: file)
        let current = try await networks.perform(.activate(file.binding))
        try await publish(current, project: owner.project)
        try await file.requireInstalled()
        guard entries[owner]?.file === file else { throw Problem("Guest replaced during hosts setup") }
    }

    func leave(_ file: HostsFile) async {
        let owner = file.binding.lease.owner
        if entries[owner]?.file === file {
            entries[owner] = nil
        }
        do {
            try await detach(file.binding)
        } catch {
            // The VM is already stopped. A lost owner must not keep it alive.
            FileHandle.standardError.write(
                Data("Network detach pending for \(owner.service): \(error)\n".utf8)
            )
        }
    }

    func detach(_ binding: NetworkBinding) async throws {
        let project = binding.lease.owner.project
        let state: NetworkSnapshot
        do {
            state = try await networks.perform(.detach(binding))
        } catch {
            // The peer may have applied the detach. Re-read before writing.
            for owner in entries.keys where owner.project == project { entries[owner]?.pending = UUID() }
            throw error
        }
        try await publish(state, project: project)
    }

    func refresh(_ owner: Owner, binding: UUID) async throws {
        guard let entry = entries[owner], entry.file.binding.id == binding, entry.pending != nil else {
            return
        }
        let file = entry.file
        let state = try await networks.perform(.inspect)
        guard state.isActive(file.binding) else {
            throw Problem("Hosts binding no longer active: \(owner.service)")
        }
        try await deliver(state, to: file)
    }

    private func publish(_ state: NetworkSnapshot, project: String) async throws {
        let recipients = entries.mapValues(\.file).filter { $0.key.project == project }
        var failures = [String]()
        await withTaskGroup(of: String?.self) { group in
            for file in recipients.values {
                group.addTask {
                    do {
                        try await self.deliver(state, to: file)
                        return nil
                    } catch { return String(describing: error) }
                }
            }
            for await failure in group { if let failure { failures.append(failure) } }
        }
        if !failures.isEmpty { throw Problem(failures.sorted().joined(separator: ", ")) }
    }

    private func deliver(_ state: NetworkSnapshot, to file: HostsFile) async throws {
        let owner = file.binding.lease.owner
        guard let delivery = entries[owner]?.begin(state, to: file) else { return }
        let applied = try await file.update(delivery)
        guard applied, entries[owner]?.pending == delivery.id else { return }

        // A successful write of an old directory is not convergence. A
        // transaction may finish detaching a departed peer without calling
        // leave again. Keep this recipient observable until that happens.
        for (peer, binding) in state.bindings where peer.project == owner.project {
            if state.names[peer] != nil, entries[peer]?.file.binding != binding { return }
        }
        entries[owner]?.pending = nil
    }
}
