import Containerization
import ContainerizationExtras
import CoreFoundation
import Domain
import NetworkAPI
import NetworkIPC
import vmnet

/// Keep the imported reference alive for the entire VM lifetime.
final class VmnetSegment: Sendable {
    nonisolated(unsafe) private let reference: vmnet_network_ref

    init(_ object: NativeObject) throws {
        var status: vmnet_return_t = .VMNET_FAILURE
        guard let ref = vmnet_network_create_with_serialization(object.value, &status) else {
            throw Problem("Cannot import network: \(status.rawValue)")
        }
        reference = ref
    }

    deinit { Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(reference)).release() }

    func interface(_ link: Link) throws -> VmnetNetwork.Interface {
        try VmnetNetwork.Interface(
            reference: reference,
            ipv4Address: CIDRv4("\(link.ip)/\(link.prefix)"),
            ipv4Gateway: IPv4Address(link.gateway),
            macAddress: MACAddress(link.mac)
        )
    }
}
