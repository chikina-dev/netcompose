import AppleRuntime
import Application
import BuildKit
import Domain
import Foundation
@_spi(DaemonHost) import Images
@_spi(DaemonHost) import Lifecycle
import LocalAPI
@_spi(NetworkDriver) import NetworkAPI
import NetworkIPC
import Orchestrator
import Persistence
import ServiceManager

extension ImageCatalog: ImageService {
    package func remove(_ permission: consuming ImageRemovalPermit) async throws -> [String] {
        try await remove(permission.targets, protecting: permission.protected)
    }
}
extension BridgeSnapshot: HostDevices {}
extension BuilderVM: BuilderLifecycle {}


private func launchAgent() throws -> Data {
    let settings = ServiceManager(home: Transport.home).daemonSettings
    return try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
}


func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--print-launch-agent"] {
        try FileHandle.standardOutput.write(contentsOf: launchAgent())
        return
    }

    let layout: URL?
    if args.isEmpty {
        layout = nil
    } else if args.count == 2, args[0] == "--oci" {
        layout = URL(fileURLWithPath: args[1])
    } else {
        throw Problem("Usage: netcomposed [--oci PATH | --print-launch-agent]")
    }

    umask(0o077)
    signal(SIGPIPE, SIG_IGN)
    let (signals, continuation) = AsyncStream<Int32>.makeStream()
    let sources = [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { continuation.yield(number) }
        source.activate()
        return source
    }
    defer { for source in sources { source.cancel() } }

    let home = Transport.home
    let listener = try Listener(home: home)
    defer { listener.close() }

    let launches = LaunchScope.forDaemon()
    let startup = Task { try await start(home: home, layout: layout, listener: listener, launches: launches) }
    let stop = Task {
        for await _ in signals {
            launches.close()
            startup.cancel()
            break
        }
    }
    defer { stop.cancel() }

    let service = try await startup.value
    if service != nil { await stop.value }
    try await finish(service, home: home, listener: listener)
}


private func finish(_ service: Service?, home: URL, listener: Listener) async throws {
    try await ShutdownSequence(home: home, listener: listener).finish(
        guests: {
            guard let service else { throw Problem("Shutdown during service startup") }
            try await service.daemon.shutdown()
        },
        network: { try await service?.retireNetwork() },
        stopNetwork: { try ServiceManager(home: home).stopNetwork() }
    )
}


private struct Service: Sendable {
    let daemon: Daemon
    let networks: any NetworkService

    func retireNetwork() async throws {
        try await networks.perform(.retireRequests)
        let final = try await networks.perform(.inspect)
        guard final.bindings.isEmpty, final.names.isEmpty, BuilderNetwork(final) == nil else {
            throw Problem("Network shutdown unconfirmed. Check system status after startup.")
        }
    }
}


private func start(
    home: URL,
    layout: URL?,
    listener: Listener,
    launches: LaunchScope
) async throws -> Service? {
    let prepared = try ServiceHome(home).prepare()
    let service: Service
    do {
        try Task.checkCancellation()
        let kernel = try await KernelRelease.arm64.prepare(in: home)
        try Task.checkCancellation()
        try ServiceManager(home: home).ensureNetwork()
        let networks = try NetworkClient(home: home)
        let builder = BuilderVM(networks: networks) {
            try await BuilderMachine(home: home, kernel: kernel, network: networks)
        }
        let runtime = try await AppleRuntime(
            home: home,
            layout: layout,
            kernel: kernel,
            builder: BuildKitBuilder(endpoint: builder),
            networks: networks
        )
        service = Service(
            daemon: Daemon(
                home: prepared,
                imageDelivery: ImageDelivery(home: prepared, catalog: runtime.catalog, launches: launches),
                clients: RequestHandling.delivery(),
                interfaces: RequestHandling.interfaces(lookup: HostInterfaces.snapshot),
                runtime: runtime,
                catalog: runtime.catalog,
                launches: launches,
                builder: builder
            ),
            networks: networks
        )
    } catch {
        if Task.isCancelled { return nil }
        throw error
    }

    let daemon = service.daemon
    do {
        try Task.checkCancellation()
        try await daemon.restore()
        try Task.checkCancellation()
        await daemon.startReconciliation()
        try Task.checkCancellation()
        try RequestHandling.serve(daemon.endpoint, on: listener, build: ServiceManager.build())
        return service
    } catch {
        listener.close()
        if Task.isCancelled { return service }
        // Restoration may already have launched guests before listener setup failed.
        try await Task { try await finish(service, home: home, listener: listener) }.value
        throw error
    }
}


do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("netcomposed: \(error)\n".utf8))
    exit(1)
}
