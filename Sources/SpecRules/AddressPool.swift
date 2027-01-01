import ContainerizationExtras
import CryptoKit
import Domain
import Foundation

package struct AddressPool: Sendable {
    package let range: CIDRv4
    private var addresses: [IPv4Address: Owner] = [:]
    private var macs: [MACAddress: Owner] = [:]


    package static func parse(_ value: String) throws -> CIDRv4 {
        let cidr = try CIDRv4(value)
        let privateRanges = try ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"].map { try CIDRv4($0) }

        guard cidr.description == value, cidr.address == cidr.lower, cidr.prefix.length <= 30,
            privateRanges.contains(where: { $0.contains(cidr.lower) && $0.contains(cidr.upper) })
        else {
            throw Problem("Expected a private IPv4 network address with usable hosts: \(value)")
        }

        return cidr
    }

    package init(_ cidr: String) throws {
        range = try Self.parse(cidr)
    }

    package func overlaps(_ other: AddressPool) -> Bool {
        range.contains(other.range.lower) || other.range.contains(range.lower)
    }


    package var isEmpty: Bool { addresses.isEmpty }

    package mutating func release(_ owner: Owner) {
        addresses = addresses.filter { $0.value != owner }
        macs = macs.filter { $0.value != owner }
    }


    package mutating func allocate(
        _ request: Attachment,
        owner: Owner,
        excluding: Set<String> = [],
        preferred: String? = nil
    ) throws -> (ip: String, mac: String) {
        let ip: IPv4Address
        if let requested = request.ip {
            ip = try IPv4Address(requested)
            guard range.contains(ip), ip > range.gateway, ip < range.upper else {
                throw Problem("Invalid or reserved IP \(ip) for \(range)")
            }
            guard addresses[ip] == nil else { throw Problem("IPv4 \(ip) already assigned on \(range)") }
        } else if let preferred, let candidate = try? IPv4Address(preferred),
            candidate > range.gateway, candidate < range.upper, addresses[candidate] == nil,
            !excluding.contains(candidate.description)
        {
            ip = candidate
        } else {
            let first = range.gateway.value + 1

            guard
                let free = (first..<range.upper.value).first(where: {
                    addresses[IPv4Address($0)] == nil && !excluding.contains(IPv4Address($0).description)
                })
            else { throw Problem("IPv4 pool exhausted on \(range)") }
            ip = IPv4Address(free)
        }

        let mac: MACAddress
        if let override = request.mac {
            mac = try MACAddress(override)
        } else {
            let identity = [owner.project, request.network.name, owner.service].joined(separator: "\0")
            mac = try MACAddress([0x02] + SHA256.hash(data: Data(identity.utf8)).prefix(5))
        }

        guard mac.isLocallyAdministered, !mac.isMulticast, macs[mac] == nil else {
            throw Problem("Invalid or duplicate MAC \(mac) on \(range)")
        }

        addresses[ip] = owner
        macs[mac] = owner
        return (ip.description, mac.description)
    }
}
