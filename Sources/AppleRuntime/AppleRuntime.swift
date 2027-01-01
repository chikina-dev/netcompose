import Containerization
import Domain
import Foundation
import Images
import Lifecycle
@_spi(NetworkDriver) import NetworkAPI
import NetworkIPC
import Synchronization

public struct AppleRuntime: RuntimeFactory {
    private let networks: NetworkClient
    public var networkService: any NetworkService { networks }
    public let catalog: ImageCatalog

    private let services: ServiceDirectory
    package var guestNames: (any GuestNames)? { services }
    private let vmm: VZVirtualMachineManager

    package init(
        home: URL,
        layout: URL?,
        kernel: URL,
        builder: any Builder,
        networks: NetworkClient
    ) async throws {
        self.networks = networks
        services = ServiceDirectory(networks)
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: kernel.path) else {
            throw Problem("Kernel unavailable: \(kernel.path)")
        }

        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"), builder: builder)
        try Task.checkCancellation()
        try await catalog.bootstrap(layout: layout)
        try Task.checkCancellation()
        let initImage = try await catalog.image(for: ImageCatalog.initImage)

        let disk = home.appendingPathComponent("vminit-\(ImageCatalog.initVersion).ext4")
        if !fm.fileExists(atPath: disk.path) {
            let temp = home.appendingPathComponent(".init-\(UUID()).ext4")
            defer { try? fm.removeItem(at: temp) }

            _ = try await InitImage(image: initImage).initBlock(at: temp, for: .linuxArm)
            try Task.checkCancellation()
            try fm.moveItem(at: temp, to: disk)
        }

        self.catalog = catalog
        vmm = Self.manager(home: home, kernel: kernel)
    }

    static func manager(home: URL, kernel: URL) -> VZVirtualMachineManager {
        let disk = home.appendingPathComponent("vminit-\(ImageCatalog.initVersion).ext4")
        return VZVirtualMachineManager(
            kernel: Kernel(path: kernel.resolvingSymlinksInPath(), platform: .linuxArm),
            initialFilesystem: .block(format: "ext4", source: disk.path, destination: "/", options: ["ro"])
        )
    }


    public func detach(_ binding: NetworkBinding) async throws {
        try await services.detach(binding)
    }

    public func resolve(_ spec: Spec) async throws -> BootConfig {
        try await catalog.resolve(spec)
    }

    public func unpack(_ config: BootConfig, to disk: DiskDestination) async throws -> FileHandle {
        try await disk.create { output in
            try await catalog.unpack(config, into: output)
        }
    }


    package func launch(_ request: consuming GuestLaunch) async -> GuestStartResult {
        let config = request.config
        let storage = request.directory
        let binding = request.binding
        let publication = request.publication
        return await GuestStartup.launch {
            let segments =
                binding.lease.links.isEmpty ? [] : try await networks.attach(binding).map(VmnetSegment.init)
            return try await prepareGuest(
                config,
                storage: storage,
                binding: binding,
                segments: segments,
                publication: publication
            )
        } onPreparationFailure: {
            if !binding.lease.links.isEmpty { try? await services.detach(binding) }
        }
    }

    private func prepareGuest(
        _ config: BootConfig,
        storage: LaunchDirectory,
        binding: NetworkBinding,
        segments: [VmnetSegment],
        publication: LaunchPublication
    ) async throws -> (GuestStartup, AppleGuest) {
        let directory = try storage.verified()
        let lease = binding.lease
        var settings = LinuxContainer.Configuration()

        try configureNetwork(&settings, spec: config.spec, links: lease.links, segments: segments)
        settings.mounts += try HostMounts.prepare(config.spec.mounts)
        if !lease.links.isEmpty { settings.mounts.append(HostsFile.mount) }

        settings.hostname = lease.owner.service
        settings.cpus = 1
        settings.memoryInBytes = 256 << 20
        settings.useInit = config.spec.useInit

        settings.process.arguments = config.arguments
        settings.process.environmentVariables = config.environment
        settings.process.workingDirectory = config.directory
        settings.process.user = .init(username: config.user)

        settings.process.stdout = try AppendLog(directory.appendingPathComponent("stdout.log"))
        settings.process.stderr = try AppendLog(directory.appendingPathComponent("stderr.log"))


        let disk = directory.appendingPathComponent("rootfs.ext4")
        let manager = TrackedMachineManager(vmm)
        let container = try LinuxContainer(
            UUID().uuidString.lowercased(),
            rootfs: .block(format: "ext4", source: disk.path, destination: "/", options: []),
            vmm: manager,
            vm: VMResources(cpus: 1, memoryInBytes: 384 << 20),
            configuration: settings
        )

        let network = try await GuestNetwork(
            segments: segments,
            services: services,
            hosts: lease.links.isEmpty ? nil : HostsFile(binding: binding, container: container),
            ports: PublishedPorts.open(
                config.spec.ports,
                address: lease.links.first?.ip,
                publication: publication
            )
        )

        let startup = GuestStartup(
            create: {
                _ = try storage.verified()
                try await container.create()
            },
            installNames: { try await network.publishNames() },
            startProcess: {
                _ = try storage.verified()
                try await container.start()
            },
            stop: { try await manager.stop(container) },
            detach: { await network.close() }
        )
        return (
            startup,
            AppleGuest(
                container: container,
                manager: manager,
                config: config,
                directory: storage,
                network: network
            )
        )
    }


    private func configureNetwork(
        _ settings: inout LinuxContainer.Configuration,
        spec: Spec,
        links: [Link],
        segments: [VmnetSegment]
    ) throws {
        settings.interfaces = try zip(segments, links).map { try $0.interface($1) }

        if !spec.dns.isEmpty {
            settings.dns = DNS(nameservers: spec.dns)
        } else if let first = links.first,
            spec.networks.contains(where: { $0.network.name == first.network && !$0.network.internalOnly })
        {
            settings.dns = DNS(nameservers: [first.gateway])
        }
    }
}


/// These resources belong to one live VM, not to its longer-lived IP lease.
private struct GuestNetwork: Sendable {
    let segments: [VmnetSegment]
    let services: ServiceDirectory
    let hosts: HostsFile?
    let ports: PublishedPorts

    func publishNames() async throws {
        if let hosts { try await services.join(hosts) }
    }

    func close() async {
        await ports.close()
        if let hosts { await services.leave(hosts) }
    }
}


private final class AppleGuest: Guest {
    private let container: LinuxContainer
    private let manager: TrackedMachineManager
    private let config: BootConfig
    private let directory: LaunchDirectory

    private let network: GuestNetwork

    private let exited = Mutex(false)

    init(
        container: LinuxContainer,
        manager: TrackedMachineManager,
        config: BootConfig,
        directory: LaunchDirectory,
        network: GuestNetwork
    ) {
        self.manager = manager
        self.network = network
        self.directory = directory
        self.container = container
        self.config = config
    }


    func wait() async throws -> Int32 {
        let code = try await container.wait().exitCode
        exited.withLock { $0 = true }
        return code
    }

    func stop() async throws {
        if !manager.isStopped, !exited.withLock({ $0 }) {
            try? await container.kill(.term)

            for _ in 0..<40 {
                if exited.withLock({ $0 }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        // Also required after a natural exit. stop forces termination if needed.
        try await manager.stop(container)
        await network.close()
    }


    func execute(_ arguments: [String], mode: Execution, permit: consuming ExecPermit) async throws -> Int32 {
        let child = GuestProcess(container: container, config: config, directory: directory)
        return try await child.run(arguments, mode: mode, permit: permit)
    }
}


final class AppendLog: Writer {
    private let file: FileHandle

    init(_ url: URL) throws {
        file = try LogAccess.append.open(url)
    }

    func write(_ data: Data) throws { try file.write(contentsOf: data) }
    func close() throws { try file.close() }
}
