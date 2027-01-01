# Your Mac and two VMs

Ping a server directly from your Mac, then connect to the same server by name from a second VM. No `ports` entry is needed.

![Mac and two VMs connected to lan](/pair.svg)

## Create a project

Save this as `compose.yml` in an empty directory. If the subnet overlaps Wi-Fi, a VPN or another VM network, change the subnet and static address together.

```yaml
name: pair
x-common: &base
  image: alpine:3.22
  command: ["sleep", "3600"]
services:
  client:
    <<: *base
    networks: [lan]
    environment:
      MESSAGE: ${MESSAGE:-hello}
    depends_on: [server]
  server:
    <<: *base
    networks:
      lan:
        ipv4_address: 172.29.231.2
networks:
  lan:
    internal: true
    ipam:
      config:
        - subnet: 172.29.231.0/24
```

## Check connectivity

```sh
netcompose config
netcompose up -d
netcompose interfaces
ping -c 1 172.29.231.2
netcompose exec client ping -c 1 server
netcompose exec server ip route
```

1. Inspect the resolved settings with `config`. This step starts no VMs.
2. Check the fixed server address and the automatic client address in `interfaces`.
3. The first ping goes from macOS over the virtual LAN. The second uses the server entry in the client’s `/etc/hosts`. macOS DNS stays unchanged.
4. `ip route` shows the guest’s routes. Both services exit after one hour.

## Clean up

```sh
netcompose down
```

`down` deletes writable layers and logs. Use `stop` and `start` to resume later.
