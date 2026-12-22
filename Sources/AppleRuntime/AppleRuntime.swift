import Containerization
import Domain
import Foundation
import Images
import Networking
import Orchestrator
import Synchronization

public struct AppleRuntime: Runtime {
    public let networks = NetworkManager { try VmnetSegment($0) }
    public let catalog: ImageCatalog

    private var images: ImageStore { catalog.store }
    private let services = ServiceDirectory()
    private let vmm: VZVirtualMachineManager

    public init(home: URL, layout: URL?, kernel: URL) async throws {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: kernel.path) else {
            throw Problem("Kernel unavailable: \(kernel.path)")
        }

        let catalog = try ImageCatalog(path: home.appendingPathComponent("images"))
        try await catalog.bootstrap(layout: layout)
        let initImage = try await catalog.store.get(reference: ImageCatalog.initImage)

        let disk = home.appendingPathComponent("vminit-\(ImageCatalog.initVersion).ext4")
        if !fm.fileExists(atPath: disk.path) {
            let temp = home.appendingPathComponent(".init-\(UUID()).ext4")
            defer { try? fm.removeItem(at: temp) }

            _ = try await InitImage(image: initImage).initBlock(at: temp, for: .linuxArm)
            try fm.moveItem(at: temp, to: disk)
        }

        self.catalog = catalog
        vmm = VZVirtualMachineManager(
            kernel: Kernel(path: kernel.resolvingSymlinksInPath(), platform: .linuxArm),
            initialFilesystem: .block(format: "ext4", source: disk.path, destination: "/", options: ["ro"])
        )
    }


    public func resolve(_ spec: Spec) async throws -> BootConfig {
        let image = try await images.get(reference: spec.image)
        let defaults = try await image.config(for: .current).config

        let inheritCommand = spec.command.isEmpty && !spec.clearCommand && spec.entrypoint == nil
        let command = inheritCommand ? (defaults?.cmd ?? []) : spec.command
        let args = (spec.entrypoint ?? defaults?.entrypoint ?? []) + command

        let inherited = (defaults?.env ?? []).filter { entry in
            let name = String(entry.prefix { $0 != "=" })
            return spec.environment[name] == nil && !spec.unset.contains(name)
        }
        let environment = inherited + spec.environment.map { $0.key + "=" + $0.value }.sorted()

        guard let first = args.first, !first.isEmpty else { throw Problem("No executable configured") }

        return BootConfig(
            spec: spec,
            digest: image.digest,
            arguments: args,
            environment: environment,
            directory: defaults?.workingDir ?? "/",
            user: defaults?.user ?? ""
        )
    }

    public func unpack(_ config: BootConfig, to disk: URL) async throws {
        let image = try await images.get(reference: config.spec.image)
        guard image.digest == config.digest else { throw Problem("Image changed during creation") }

        _ = try await EXT4Unpacker(capacityInBytes: 512 << 20).unpack(image, for: .current, at: disk)
    }


    public func launch(_ config: BootConfig, directory: URL, links: [BoundLink]) async throws -> any Guest {
        var settings = LinuxContainer.Configuration()

        try configureNetwork(&settings, spec: config.spec, links: links)
        settings.mounts += try HostMounts.prepare(config.spec.mounts)
        let hosts = try HostsFile(directory: directory, links: links)
        if let hosts { settings.mounts.append(hosts.mount) }

        settings.hostname = directory.lastPathComponent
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
        let container = try LinuxContainer(
            UUID().uuidString.lowercased(),
            rootfs: .block(format: "ext4", source: disk.path, destination: "/", options: []),
            vmm: vmm,
            vm: VMResources(cpus: 1, memoryInBytes: 384 << 20),
            configuration: settings
        )

        let network = try await GuestNetwork(
            services: services,
            hosts: hosts,
            ports: PublishedPorts.open(config.spec.ports, address: links.first?.link.ip)
        )

        do {
            try await container.create()
            try await network.publishNames()
            try await container.start()
        } catch {
            try? await network.close()
            try? await container.stop()
            throw error
        }

        return AppleGuest(container: container, config: config, directory: directory, network: network)
    }


    private func configureNetwork(
        _ settings: inout LinuxContainer.Configuration,
        spec: Spec,
        links: [BoundLink]
    ) throws {
        settings.interfaces = try links.map { link in
            guard let segment = link.segment as? VmnetSegment else {
                throw Problem("Invalid network adapter")
            }
            return try segment.interface(link.link)
        }

        if !spec.dns.isEmpty {
            settings.dns = DNS(nameservers: spec.dns)
        } else if let first = links.first, let segment = first.segment as? VmnetSegment, !segment.internalOnly
        {
            settings.dns = DNS(nameservers: [first.link.gateway])
        }
    }
}


/// These resources belong to one live VM, not to its longer-lived IP lease.
private struct GuestNetwork: Sendable {
    let services: ServiceDirectory
    let hosts: HostsFile?
    let ports: PublishedPorts

    func publishNames() async throws {
        if let hosts { try await services.join(hosts) }
    }

    func close() async throws {
        await ports.close()
        if let hosts { try await services.leave(hosts) }
    }
}


private final class AppleGuest: Guest {
    private let container: LinuxContainer
    private let config: BootConfig
    private let directory: URL

    private let network: GuestNetwork

    private let exited: ExitSignal
    private let completion: Task<Int32, Error>

    init(container: LinuxContainer, config: BootConfig, directory: URL, network: GuestNetwork) {
        self.network = network
        self.directory = directory
        self.container = container
        self.config = config

        let signal = ExitSignal()
        exited = signal
        completion = Task {
            let code = try await container.wait().exitCode
            signal.done.withLock { $0 = true }
            return code
        }
    }


    func wait() async throws -> Int32 { try await completion.value }

    func stop() async throws {
        if !exited.done.withLock({ $0 }) {
            try? await container.kill(.term)

            for _ in 0..<40 {
                if exited.done.withLock({ $0 }) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        // Also required after a natural exit. stop forces termination if needed.
        try await container.stop()
        try await network.close()
    }


    func execute(_ arguments: [String], mode: Execution) async throws -> Int32 {
        let child = GuestProcess(container: container, config: config, directory: directory)
        return try await child.run(arguments, mode: mode)
    }
}


private final class ExitSignal: Sendable {
    let done = Mutex(false)
}


final class AppendLog: Writer {
    private let file: FileHandle

    init(_ url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_APPEND | O_CLOEXEC | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Problem("Cannot open \(url.lastPathComponent)") }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func write(_ data: Data) throws { try file.write(contentsOf: data) }
    func close() throws { try file.close() }
}
