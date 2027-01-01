# Networking

| Setting | Mac connectivity | Outbound route |
|---|---|---|
| Default NAT | Direct virtual IP | Via NAT |
| `internal: true` | Mac and VMs on the same virtual LAN | No NAT on this NIC |
| `network_mode: none` | No guest NIC | None |

## Static addresses

Set the IPv4 subnet in `networks.<name>.ipam.config` using `subnet`. Services may set `networks.<name>.ipv4_address` and `mac_address`. Omit them for automatic IP and MAC assignment.

The Mac can reach guests on an internal network. A guest with multiple interfaces may also have an outbound route through another NAT network.

## Published ports

`127.0.0.1:8080:80` forwards port 8080 on the Mac to port 80 on the first NIC. TCP is the default. Append `/udp` for UDP. Applications listening only on guest loopback cannot receive traffic on the NIC address.

Guests sharing a project network can use service names. The [lab](../guide/lab) uses the IP address from macOS.
