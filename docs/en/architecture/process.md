# Processes and IPC

<Diagram graph="flowchart TD
  CLI[netcompose] -->|Unix socket| D[netcomposed]
  D -->|XPC| N[netcompose-networkd]
  D --> S[(SQLite)]
  D --> R[Apple Containerization]
  N --> V[vmnet]
  R --> G[Linux VM]
  V --- G" />

`netcompose config` runs entirely in the CLI. With `netcompose up -d`, containers keep running after you close the terminal. Two daemons on the Mac manage the VMs and their networks.

## Three executables on your Mac

- `netcompose` parses arguments and resolves the Compose project. The `config` command finishes locally. Requests travel over a Unix domain socket, including interactive streams for `exec -it` and disconnects.
- `netcomposed` prepares storage and restores projects. It starts periodic reconciliation before accepting new commands.
- `netcompose-networkd` reserves virtual networks and manages leases and attachments. It passes network references to the VM runtime over XPC.

## How this relates to Apple’s container

[Apple’s container](https://github.com/apple/container) and netcompose both use [Containerization](https://github.com/apple/containerization) to run lightweight VMs on macOS. netcompose calls the library directly and manages static IPs, dependencies, shutdown and recovery across a Compose project. It manages its own images and projects.

Commands such as `up`, `exec` and `down` follow the Compose workflow. Check the [supported YAML](../reference/compose) before importing a project.
