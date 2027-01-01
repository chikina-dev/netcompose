# Your Mac and two VMs

Each Linux container runs in its own VM. The Mac joins the same virtual LAN as the two guests.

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

The server uses a fixed IP. The client gets a free address at startup. With `internal: true`, neither container can use this LAN for outbound internet access.

## Start both containers

```sh
netcompose config
netcompose up -d
netcompose interfaces
```

Inspect the expanded settings with `config`, start both containers in the background with `up -d`, then find `172.29.231.2` next to `server` in the output of `interfaces`.

## From your Mac, use the IP address

```sh
ping -c 1 172.29.231.2
```

A reply from `172.29.231.2` confirms direct connectivity. The Compose file has no `ports` entry.

## From the client, try the service name

```sh
netcompose exec client ping -c 1 server
netcompose exec client cat /etc/hosts
netcompose exec server ip route
```

This ping runs inside `client`. Its `/etc/hosts` maps `server` to the same address. The name is local to guests on the shared network. The last command prints the server’s routing table.

## Clean up

Both containers exit after an hour. To remove the writable layers and logs, run the following command.

```sh
netcompose down
```

Use `netcompose stop` and `netcompose start` to pause and resume the experiment.
