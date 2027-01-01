import Domain
import Foundation
import NetworkAPI
import NetworkIPC
import Networking

do {
    guard CommandLine.arguments.count == 2 else { throw Problem("Expected home directory") }
    let home = URL(fileURLWithPath: CommandLine.arguments[1])
    let manager = NetworkManager { try VmnetSegment($0) }
    let listener = try NetworkListener(home: home, instance: manager.instance) { command, session, delivery in
        let snapshot = try await manager.receive(command, session: session, delivery: delivery)
        var attachments = [LeaseID: NativeObject]()
        if case .attach(let binding) = command {
            let lease = binding.lease
            let segments = try await manager.interfaces(for: binding, session: session)
            for (link, handle) in zip(lease.links, segments) {
                guard let segment = handle as? VmnetSegment else { throw Problem("Unexpected network") }
                attachments[link.id] = try segment.transfer()
            }
        }
        return (snapshot, attachments)
    }
    withExtendedLifetime(listener) { dispatchMain() }
} catch {
    FileHandle.standardError.write(Data("netcompose-networkd: \(error)\n".utf8))
    exit(1)
}
