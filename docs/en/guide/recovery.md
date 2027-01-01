# Troubleshooting

If you cannot reach `server` in [the two-container example](./lab), start here. For other configurations replace `pair` with your project name and `server` with the service name.

```sh
netcompose system status
netcompose -p pair ps
netcompose -p pair interfaces
netcompose -p pair logs server
```

## Cannot connect to the daemon

Check `system status`. If the daemon is running, verify that the CLI and daemon versions match and that both use the same `NETCOMPOSE_HOME`.

## ps shows restarting

If `system status` reports `network retry`, the daemon is retrying network allocation. Look for duplicate static addresses and subnets that overlap Wi-Fi or VPN routes.

When retries run out, the `Blocked` line identifies the service and network. Resolve the conflict and run `netcompose start server`. If the first `up` failed before creating the container, repeat `up`.

For an unconfirmed connection after a network daemon restart, run `netcompose stop server`, then `netcompose start server`.

## The name resolves but the connection fails

The guest gets its `/etc/hosts` entries before the application starts. Compare the address in `interfaces` with the one the app listens on. Check `logs` for startup errors.

## Cleanup remains after down

The daemon tracks the old disk until removal is safe. Check the reason in `system status` and stop any process holding the disk open.

## Migration stopped

Keep both the source files and their copies. Check available disk space and make sure the old daemon has stopped. Restart after fixing the cause. If the command reports `Imported`, the import succeeded. Check your selection and rerun the command.

Files of unknown ownership in an old `.creating-<UUID>` directory are preserved. Stop the daemon, back up the whole data directory and verify that no service uses the files. Only then move that directory outside the data directory and restart.
