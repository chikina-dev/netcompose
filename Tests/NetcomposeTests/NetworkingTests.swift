import Domain
import Foundation
import Networking
import Synchronization
import Testing

private final class Segment: NetworkSegment {
    let subnet: String
    let onClose: @Sendable () -> Void

    init(_ subnet: String, onClose: @escaping @Sendable () -> Void = {}) {
        self.subnet = subnet
        self.onClose = onClose
    }

    deinit { onClose() }
}


private let a = Owner(project: "demo", service: "api")
private let b = Owner(project: "demo", service: "db")
private let lan = NetworkConfig(name: "lan", subnet: "172.29.231.0/24", internalOnly: true)
private let wan = NetworkConfig(name: "wan", subnet: "172.29.232.0/24")


@Test func fixedAddressWinsEvenIfDynamicServiceSortsFirst() async throws {
    let manager = NetworkManager { Segment($0.subnet!) }

    let assigned = try await manager.reserve([
        a: [Attachment(lan)], b: [Attachment(lan, ip: "172.29.231.2")],
    ])

    #expect(assigned[a]?.links.first?.ip == "172.29.231.3")
    #expect(assigned[b]?.links.first?.ip == "172.29.231.2")
}


@Test func partialFailureReleasesNewSegmentsOnly() async throws {
    let released = Mutex<[String]>([])
    let manager = NetworkManager { config in
        if config.name == "unavailable" { throw Problem("busy") }
        return Segment(config.subnet!) { released.withLock { $0.append(config.name) } }
    }

    let old = try await manager.reserve([a: [Attachment(lan)]])
    let busy = NetworkConfig(name: "unavailable", subnet: "172.29.233.0/24")

    await #expect(throws: Problem.self) {
        try await manager.reserve([b: [Attachment(wan), Attachment(busy)]])
    }

    #expect(released.withLock { $0 } == ["wan"])
    let stillHere = try await manager.reserve([a: [Attachment(lan)]])
    #expect(old[a]?.id == stillHere[a]?.id)
}


@Test func exhaustionReleaseAndLateRelease() async throws {
    let tiny = NetworkConfig(name: "tiny", subnet: "10.1.2.0/30")
    let manager = NetworkManager { Segment($0.subnet!) }

    let old = try #require(try await manager.reserve([a: [Attachment(tiny)]])[a])
    await #expect(throws: Problem.self) { try await manager.reserve([b: [Attachment(tiny)]]) }
    await manager.release(old)

    let next = try #require(try await manager.reserve([a: [Attachment(tiny)]])[a])
    #expect(old.id != next.id)

    await manager.release(old)
    await #expect(throws: Problem.self) { try await manager.reserve([b: [Attachment(tiny)]]) }

    await manager.release(next)
    let last = try await manager.reserve([b: [Attachment(tiny)]])
    #expect(last[b]?.links.first?.ip == "10.1.2.2")
}


@Test func nicOrderAndStableMAC() async throws {
    let manager = NetworkManager { Segment($0.subnet ?? "192.168.90.0/24") }
    let auto = NetworkConfig(name: "auto")
    let first = try #require(try await manager.reserve([a: [Attachment(lan), Attachment(auto)]])[a])

    #expect(first.links.map(\.network) == ["auto", "lan"])
    #expect(first.links.map(\.guest) == ["eth0", "eth1"])
    #expect(first.links.map(\.ip) == ["192.168.90.2", "172.29.231.2"])
    #expect(first.links[0].mac != first.links[1].mac)

    await manager.release(first)
    let next = try await manager.reserve([a: [Attachment(lan, ip: "172.29.231.20")]])
    #expect(next[a]?.links.first?.mac == first.links[1].mac)
}


@Test func invalidOrConflictingNetworks() async throws {
    let manager = NetworkManager { Segment($0.subnet ?? "192.168.90.0/24") }

    for ip in ["172.29.231.0", "172.29.231.1", "172.29.231.255", "172.29.232.10", "172.29.231.09"] {
        await #expect(throws: (any Error).self) { try await manager.reserve([a: [Attachment(lan, ip: ip)]]) }
    }

    for cidr in ["172.29.231.1/24", "0.0.0.0/0", "192.168.0.0/31", "10.0.0.0/32", "192.168.0.0/12"] {
        let invalid = NetworkConfig(name: "invalid", subnet: cidr)
        await #expect(throws: (any Error).self) { try await manager.reserve([a: [Attachment(invalid)]]) }
    }

    let mac = "02:aa:bb:cc:dd:ee"
    let lease = try await manager.reserve([a: [Attachment(lan, mac: mac)]])
    #expect(lease[a]?.links.first?.mac == mac)

    let overlapping = NetworkConfig(name: "overlap", subnet: "172.29.231.128/25")
    let conflict = NetworkConfig(name: "lan", subnet: lan.subnet, internalOnly: false)
    for list in [
        [Attachment(lan, ip: "172.29.231.2")], [Attachment(lan, mac: mac)],
        [Attachment(lan, mac: "03:aa:bb:cc:dd:ee")], [Attachment(overlapping)],
        [Attachment(lan), Attachment(lan)], [Attachment(conflict)],
    ] {
        await #expect(throws: Problem.self) { try await manager.reserve([b: list]) }
    }

    let other = Owner(project: "other", service: "api")
    await #expect(throws: Problem.self) { try await manager.reserve([other: [Attachment(lan)]]) }
}


@Test func fixedIPNeedsExplicitSubnet() async throws {
    let manager = NetworkManager { _ in Segment("192.168.90.0/24") }

    await #expect(throws: Problem.self) {
        try await manager.reserve([a: [Attachment(NetworkConfig(name: "lan"), ip: "192.168.90.10")]])
    }
}


@Test func hostNICMustMatchCurrentBridgeAndMAC() {
    let config = """
        bridge100: flags=8a63<UP,BROADCAST,RUNNING>
            inet 172.16.3.1 netmask 0xffffff00
            member: vmenet2 flags=20003<LEARNING,DISCOVER,VIRTIO>
            Address cache:
                2:0:ab:0:0:1 Vlan1 vmenet2 1190 flags=0<>
        """

    func lookup(_ text: String) -> String? {
        BridgeSnapshot(text).device(gateway: "172.16.3.1", mac: "02:00:ab:00:00:01")
    }

    #expect(lookup(config) == "vmenet2")
    #expect(lookup(config.replacingOccurrences(of: "172.16.3.1", with: "172.16.4.1")) == nil)
    #expect(lookup(config.replacingOccurrences(of: "member: vmenet2", with: "member: vmenet3")) == nil)
    #expect(lookup(config.replacingOccurrences(of: "Vlan1 vmenet2", with: "Vlan1 vmenet0")) == nil)
    #expect(lookup(config.replacingOccurrences(of: "2:0:ab", with: "2:0:ac")) == nil)
    #expect(lookup(config + "\n" + config.replacingOccurrences(of: "vmenet2", with: "vmenet5")) == nil)
}


@Test func legacyOfflineConfigRemainsOffline() throws {
    let legacy = Data(#"{"image":"app","command":["sleep"],"restart":{"no":{}}}"#.utf8)
    let spec = try JSONDecoder().decode(Spec.self, from: legacy)
    #expect(spec.networks.isEmpty)
}


@Test func holdingInterfaceMetadataDoesNotKeepASubnetReserved() async throws {
    let released = Mutex(false)
    let manager = NetworkManager { config in
        Segment(config.subnet!) { released.withLock { $0 = true } }
    }

    let lease = try #require(try await manager.reserve([a: [Attachment(lan)]])[a])
    let snapshot = lease.links

    await manager.release(lease)
    await #expect(throws: Problem.self) { try await manager.bind(lease) }

    #expect(snapshot.first?.ip == "172.29.231.2")
    #expect(released.withLock { $0 })
}


@Test func concurrentAssignmentsCannotDuplicateAnIP() async throws {
    let manager = NetworkManager { Segment($0.subnet!) }

    let ips = try await withThrowingTaskGroup(of: String.self) { group in
        for i in 0..<48 {
            group.addTask {
                let owner = Owner(project: "demo", service: "service-\(i)")
                let lease = try await manager.reserve([owner: [Attachment(lan)]])
                return try #require(lease[owner]?.links.first?.ip)
            }
        }

        var unique = Set<String>()
        for try await address in group { unique.insert(address) }
        return unique
    }

    #expect(ips.count == 48)
}


@Test func serviceNamesFollowSharedInterfacesAndActiveOwners() async throws {
    let manager = NetworkManager { Segment($0.subnet!) }
    let other = Owner(project: "other", service: "db")
    let isolated = Owner(project: "demo", service: "isolated")
    let separate = NetworkConfig(name: "lan", subnet: "172.29.234.0/24")
    let leases = try await manager.reserve([
        a: [Attachment(lan), Attachment(wan)],
        b: [Attachment(lan, ip: "172.29.231.8"), Attachment(wan, ip: "172.29.232.8")],
        isolated: [Attachment(NetworkConfig(name: "isolated", subnet: "172.29.235.0/24"))],
        other: [Attachment(separate, ip: "172.29.234.8")],
    ])

    var names = ServiceNames()
    for owner in [a, isolated, other] {
        names.register(owner, links: try #require(leases[owner]).links)
    }
    #expect(names.addresses(for: a)["db"] == nil)
    #expect(names.addresses(for: a)["isolated"] == nil)

    let original = try #require(leases[b])
    names.register(b, links: original.links)
    #expect(names.addresses(for: a)["db"] == "172.29.232.8")
    #expect(names.addresses(for: other)["db"] == "172.29.234.8")

    names.remove(b)
    await manager.release(original)
    #expect(names.addresses(for: a)["db"] == nil)
    #expect(names.addresses(for: other)["db"] == "172.29.234.8")

    let replacement = try await manager.reserve([b: [Attachment(lan, ip: "172.29.231.9")]])
    names.register(b, links: try #require(replacement[b]).links)
    #expect(names.addresses(for: a)["db"] == "172.29.231.9")
}
