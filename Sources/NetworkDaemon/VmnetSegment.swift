import ContainerizationExtras
import CoreFoundation
import Darwin
import Domain
import NetworkAPI
import NetworkIPC
import Networking
import vmnet

/// The vmnet object is immutable after creation. Its lifetime is shared by all
/// VZ attachments on this segment; dropping the final reference releases it.
final class VmnetSegment: NetworkSegment {
    nonisolated(unsafe) private let reference: vmnet_network_ref
    let subnet: String
    let internalOnly: Bool

    init(_ spec: NetworkConfig) throws {
        internalOnly = spec.internalOnly

        var status: vmnet_return_t = .VMNET_FAILURE
        let mode: operating_modes_t = internalOnly ? .VMNET_HOST_MODE : .VMNET_SHARED_MODE
        guard let config = vmnet_network_configuration_create(mode, &status) else {
            throw Problem("vmnet configuration failed: \(status.rawValue)")
        }
        defer { Self.release(config) }
        vmnet_network_configuration_disable_dhcp(config)

        if let value = spec.subnet {
            let range = try CIDRv4(value)
            var gateway = in_addr(s_addr: range.gateway.value.bigEndian)
            var mask = in_addr(s_addr: range.prefix.prefixMask32.bigEndian)
            guard vmnet_network_configuration_set_ipv4_subnet(config, &gateway, &mask) == .VMNET_SUCCESS
            else {
                throw Problem("vmnet rejected subnet \(value)")
            }
        }

        guard let ref = vmnet_network_create(config, &status) else {
            let reason =
                "Cannot reserve \(spec.name) (\(spec.subnet ?? "automatic")), vmnet status \(status.rawValue)"
            if status == .VMNET_FAILURE { throw HostUnavailable(reason) }
            throw Problem(reason)
        }

        var address = in_addr()
        var mask = in_addr()
        vmnet_network_get_ipv4_subnet(ref, &address, &mask)
        let bits = UInt32(bigEndian: mask.s_addr)
        let base = UInt32(bigEndian: address.s_addr) & bits

        do {
            subnet = try CIDRv4(lower: IPv4Address(base), upper: IPv4Address(base | ~bits)).description
        } catch {
            Self.release(ref)
            throw error
        }

        reference = ref
    }

    deinit { Self.release(reference) }


    func transfer() throws -> NativeObject {
        var status: vmnet_return_t = .VMNET_FAILURE
        guard let value = vmnet_network_copy_serialization(reference, &status) else {
            throw Problem("Cannot transfer network: \(status.rawValue)")
        }
        return NativeObject(value)
    }

    // Both create functions return CF_RETURNS_RETAINED OpaquePointers.
    // Swift ARC does not balance those ownership transfers.
    private static func release(_ pointer: OpaquePointer) {
        Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(pointer)).release()
    }
}
