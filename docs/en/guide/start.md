# Installation and updates

You need an Apple silicon Mac running macOS 26 or later. Homebrew installs everything needed to run netcompose, including the CLI and two daemons. You can skip Xcode, Java and Apple’s `container` command.

## First start

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

The first start downloads a Linux kernel and the VM initialization image. Once `netcompose system status` shows the service is running, [ping a container from your Mac](./lab).

Homebrew starts the service again when you log in. For on-demand use, replace `brew services start netcompose` with `netcompose system start` and stop it with `netcompose system stop`.

## Update with Homebrew

Stop the current daemon first.

```sh
brew services stop netcompose
```

**Back up your data here before upgrading from v0.1.0.** Copy the entire `~/Library/Application Support/netcompose` directory or your custom `NETCOMPOSE_HOME`. Back up shared host files separately.

```sh
brew update
brew upgrade netcompose
brew services start netcompose
netcompose system status
```

The first start of v0.2.0 imports settings (formats v1 and v2), writable layers, logs and manual stops from v0.1.0. The importer removes each original after verifying its copy. Migration may have progressed even if startup failed.

To roll back, stop the daemon and restore both the old binaries and the data backup. Keep all three executables on the same release. Migration from development builds is unsupported.

[Recover from an interrupted import](./recovery)

## Uninstall

```sh
brew services stop netcompose
brew uninstall netcompose
```

Container data stays on disk.
