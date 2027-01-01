import Containerization
import Domain
import Foundation
@_spi(NetworkDriver) import NetworkAPI
import NetworkIPC
import Synchronization

/// A private NAT segment, persistent builder disk and a socket accessible only to this user.
public final class BuilderMachine: Sendable {
    public let socket: URL
    public let generation = UUID()

    private let disk: BuilderDisk
    private let manager: TrackedMachineManager
    private let container: LinuxContainer
    private let network: NetworkClient
    private let binding: NetworkBinding
    private let segment: VmnetSegment
    private let log = LifecycleLog()

    // moby/buildkit:v0.35.2, linux/arm64. Changing the pin creates a new disk.
    private static let digest = "4ced43efad7d811fc855b028a442164fc4fd1129a92bd3b92217740b150dee7b"

    package init(home: URL, kernel: URL, network: NetworkClient) async throws {
        let directory = home.appendingPathComponent("builder", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        socket = directory.appendingPathComponent("control.sock")
        guard socket.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw Problem("BuildKit socket path is too long. Use a shorter NETCOMPOSE_HOME.")
        }

        let cache = try await Self.prepareDisk(directory)
        self.network = network
        let builder = BuilderID(generation)
        var pending: NetworkBinding?
        do {
            let allocation = try await network.registerBuilder(
                builder,
                link: Attachment(NetworkConfig(name: "nat"))
            )
            guard let link = allocation.links.first else {
                throw Problem("Missing builder network")
            }
            let connection = NetworkBinding(allocation)
            pending = connection
            guard let object = try await network.attach(connection).first else {
                throw Problem("Missing builder interface")
            }
            binding = connection
            segment = try VmnetSegment(object)
            let settings = try Self.configuration(segment: segment, link: link, socket: socket, log: log)
            disk = try BuilderDisk(cache: cache)
            manager = TrackedMachineManager(AppleRuntime.manager(home: home, kernel: kernel))
            container = try LinuxContainer(
                generation.uuidString.lowercased(),
                rootfs: .block(format: "ext4", source: disk.working.path, destination: "/", options: []),
                vmm: manager,
                vm: VMResources(cpus: 2, memoryInBytes: 2560 << 20),
                configuration: settings
            )
        } catch {
            if let pending { _ = try? await network.perform(.detach(pending)) }
            try? await network.unregisterBuilder(builder)
            throw error
        }
    }


    public func start() async throws {
        try await container.create()
        try await network.perform(.activate(binding))
        try await container.start()
    }

    public func wait() async throws -> Int32 { try await container.wait().exitCode }

    public func finishStartup() -> String { log.finish() }

    public var isStopped: Bool { manager.isStopped }

    public func stop(saveCache: Bool) async throws {
        await removeEmptyWorkerGroup()
        log.beginShutdown()
        let requested = (try? await container.kill(.term)) != nil
        let exit = try? await container.wait(timeoutInSeconds: 5)

        do {
            try await container.stop()
        } catch {
            // A failed LinuxContainer cannot be stopped a second time. Check the VM itself.
            try await manager.ensureStopped()
            try await releaseNetwork()
            if saveCache { throw error }
            return
        }

        try await manager.ensureStopped()
        try await releaseNetwork()
        let reason = log.finish()
        if Self.canCommitCache(
            saveCache: saveCache,
            terminated: requested,
            exitCode: exit?.exitCode,
            reason: reason
        ) {
            try disk.commit()
        }
    }

    static func canCommitCache(
        saveCache: Bool,
        terminated: Bool,
        exitCode: Int32?,
        reason: String = ""
    ) -> Bool {
        guard saveCache, terminated else { return false }
        if exitCode == 0 { return true }

        // BuildKit v0.35.2 also exits 1 after GracefulStop on an explicit SIGTERM.
        guard exitCode == 1 else { return false }
        return reason.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("buildkitd:") })
            == "buildkitd: got SIGTERM/SIGINT, forcing shutdown"
    }

    private func removeEmptyWorkerGroup() async {
        // runc leaves an empty threaded subtree which vminitd cannot cgroup.kill.
        // Only rmdir the empty worker parent, never a live build's cgroup.
        if let cleanup = try? await container.exec(
            UUID().uuidString,
            configuration: { process in
                process.arguments = ["/bin/rmdir", "/sys/fs/cgroup/buildkit"]
            }
        ) {
            try? await cleanup.start()
            _ = try? await cleanup.wait(timeoutInSeconds: 2)
            try? await cleanup.delete()
        }
    }


    private func releaseNetwork() async throws {
        try await network.perform(.detach(binding))
        try await network.perform(.release(binding.lease))
        try await network.unregisterBuilder(BuilderID(generation))
    }

    private static func configuration(
        segment: VmnetSegment,
        link: Link,
        socket: URL,
        log: LifecycleLog
    ) throws -> LinuxContainer.Configuration {
        var settings = LinuxContainer.Configuration()
        settings.cpus = 2
        settings.memoryInBytes = 2 << 30
        settings.interfaces = [try segment.interface(link)]
        settings.dns = DNS(nameservers: [link.gateway])
        settings.hostname = "buildkit"
        settings.sockets = [
            .init(source: URL(fileURLWithPath: "/buildkit.sock"), destination: socket, direction: .outOf)
        ]

        settings.process.arguments = [
            "/usr/bin/buildkitd", "--addr", "unix:///buildkit.sock",
            "--oci-worker=true", "--containerd-worker=false", "--oci-worker-snapshotter=native",
            "--oci-worker-net=host",
        ]
        settings.process.environmentVariables = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        ]
        settings.process.capabilities = .init(
            capabilities: LinuxCapabilities.defaultOCICapabilities.bounding + [.sysAdmin, .sysResource]
        )
        settings.process.stdout = log
        settings.process.stderr = log

        return settings
    }


    private static func prepareDisk(_ directory: URL) async throws -> URL {
        let disk = directory.appendingPathComponent("buildkit-\(digest).ext4")
        if FileManager.default.fileExists(atPath: disk.path) { return disk }

        let store = try ImageStore(path: directory.appendingPathComponent("images"))
        let reference = "docker.io/moby/buildkit@sha256:" + digest
        let image: Image
        if let cached = try await store.getOrNil(reference: reference) {
            image = cached
        } else {
            image = try await store.pull(reference: reference, platform: .current)
        }

        let staging = directory.appendingPathComponent(".creating-\(UUID()).ext4")
        defer { try? FileManager.default.removeItem(at: staging) }

        _ = try await EXT4Unpacker(capacityInBytes: 12 << 30, journal: .default).unpack(
            image,
            for: .current,
            at: staging
        )
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: disk)
        return disk
    }
}


/// Only a cleanly stopped VM may advance the cache. On APFS, copyItem clones
/// the sparse disk and the live guest writes only to its own copy.
private final class BuilderDisk: Sendable {
    let working: URL
    private let cache: URL

    init(cache: URL) throws {
        self.cache = cache
        working = cache.deletingLastPathComponent().appendingPathComponent(".working-\(UUID()).ext4")
        do {
            try FileManager.default.copyItem(at: cache, to: working)
        } catch {
            try? FileManager.default.removeItem(at: working)
            throw error
        }
    }

    func commit() throws {
        guard rename(working.path, cache.path) == 0 else {
            throw Problem("Cannot save BuildKit cache: \(String(cString: strerror(errno)))")
        }
    }

    deinit { try? FileManager.default.removeItem(at: working) }
}


/// Capture only startup and shutdown. Never retain logs while executing a build.
private final class LifecycleLog: Writer {
    private let buffer = Mutex<Data?>(Data())

    func write(_ data: Data) throws {
        buffer.withLock { bytes in
            guard bytes != nil else { return }
            bytes?.append(data.suffix(8192))
            if let size = bytes?.count, size > 8192 { bytes?.removeFirst(size - 8192) }
        }
    }

    func close() throws {}

    func beginShutdown() { buffer.withLock { $0 = Data() } }

    func finish() -> String {
        buffer.withLock { bytes in
            defer { bytes = nil }
            return String(decoding: bytes ?? Data(), as: UTF8.self)
        }
    }
}
