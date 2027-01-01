# netcompose

[![CI](https://github.com/chikina-dev/netcompose/actions/workflows/ci.yml/badge.svg)](https://github.com/chikina-dev/netcompose/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/chikina-dev/netcompose)](https://github.com/chikina-dev/netcompose/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

[日本語](README.md) · English | [Documentation](https://chikina-dev.github.io/netcompose/en/) · [CLI](https://chikina-dev.github.io/netcompose/en/reference/cli.html) · [Examples](Examples/)

Like [Apple’s `container`](https://github.com/apple/container), netcompose runs Linux containers on your Mac. Define each service’s static IP and networks in `compose.yml`, then start the whole project with `netcompose up -d`.

For example, two web servers can both listen on port 80. Open `http://172.29.231.2/` and `http://172.29.231.3/` directly from macOS without setting up port forwarding.

If you’ve used `container`, commands such as `netcompose logs web` and `netcompose exec -it web sh` will feel familiar. You can use netcompose without installing Apple’s CLI.

## Installation

Requires an Apple silicon Mac running macOS 26 or later.

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

The first start downloads a Linux kernel and an initialization image. If you prefer to start the daemon on demand, replace the second command with `netcompose system start`.

> [!IMPORTANT]
> Before upgrading from v0.1.0, stop the daemon and back up the data directory.
> The first start migrates existing data. See the [upgrade instructions](https://chikina-dev.github.io/netcompose/en/guide/start.html).

## Run nginx at a fixed IP

Save the following as `compose.yml` in an empty directory. If this subnet overlaps your LAN or VPN, change the subnet and the static IP together.

```yaml
name: demo
services:
  web:
    image: nginx:alpine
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

Run these commands in a terminal on your Mac.

```sh
netcompose up -d
netcompose interfaces
curl http://172.29.231.2/
```

The nginx welcome page confirms that your Mac can reach the container through the virtual LAN. The Mac can connect even when the network is marked `internal: true`.

Run `netcompose down` to remove the container, its writable layer and its logs. To keep the data, use `netcompose stop` and resume with `netcompose start`.

## Guides

- [Connect two containers by service name](https://chikina-dev.github.io/netcompose/en/guide/lab.html)
- [Serve local HTML with nginx](https://chikina-dev.github.io/netcompose/en/guide/development.html)
- [Supported Compose YAML fields](https://chikina-dev.github.io/netcompose/en/reference/compose.html)
- [Troubleshoot startup and networking](https://chikina-dev.github.io/netcompose/en/guide/recovery.html)

## How netcompose relates to Apple’s container

Both tools use [Apple Containerization](https://github.com/apple/containerization) to run each container in a lightweight Linux VM. netcompose manages its own images and containers. Choose NAT, host-only networking or no NIC. A VM can also join several networks through separate interfaces.

## Contributing

The [contributor guide](https://chikina-dev.github.io/netcompose/en/development/contributing.html) explains how to build from source and run tests. To [report a bug](https://github.com/chikina-dev/netcompose/issues), include the macOS and netcompose versions, the smallest configuration that reproduces the problem and the commands you ran. Redact credentials and private environment values.

## License

[MIT](LICENSE) © chikina-dev

Translated from [Japanese](README.md) using AI.
