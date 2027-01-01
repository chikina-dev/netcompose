# Installation and updates

Use an Apple silicon Mac running macOS 26 or later. Homebrew installs the CLI and both daemons. Xcode, Java and Apple’s `container` command are optional for users.

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

Wait for the first kernel and initialization image download. To start only for this session, replace `brew services start netcompose` with `netcompose system start`.

Try [Your Mac and two VMs](./lab).

## Before updating

Stop the daemon and back up the entire data directory, plus any host files you want to preserve. The default is `~/Library/Application Support/netcompose`. Use your configured path if you set `NETCOMPOSE_HOME`.

```sh
brew services stop netcompose
```

Back up the data directory now, before upgrading.

```sh
brew update
brew upgrade netcompose
brew services start netcompose
netcompose system status
```

## Upgrading from v0.1.0

The first start migrates configuration versions 1 and 2, writable disks, logs and manual stop state. Verified copies replace the original files. Migration can progress before startup completes. To roll back, stop the daemon and restore the backup together with the older binaries.

Use the CLI and both daemons from the same distribution. Development snapshots have no migration guarantee. If migration stops, preserve the data and follow [Troubleshooting](./recovery).

## Uninstall

```sh
brew services stop netcompose
brew uninstall netcompose
```

The data directory remains.
