# Troubleshooting

Check daemon health first, then narrow the investigation to one project and service.

```sh
netcompose system status
netcompose -p pair ps
netcompose -p pair interfaces
netcompose -p pair logs server
```

| Symptom | What to check |
|---|---|
| CLI cannot connect | Check that the binaries and `NETCOMPOSE_HOME` match. Restart using your chosen service manager. |
| Fixed subnet unavailable | Check LANs, VPNs and existing projects. Retry the failed explicit command after resolving the conflict. |
| `restarting` and `network retry` | A retry is scheduled. If the budget runs out, inspect the `Blocked` entry and run `netcompose start server` once the range is available. |
| Unconfirmed connection after the network daemon changes | Use `stop` on the affected service, then `start` after the stop completes. |
| The name resolves but connections fail | Check logs and the listening address. Hosts entries can precede application readiness. |
| Work remains after removal | Disk reclamation or confirmation may still be pending. Resolve the reported cause and check again. |

## Interrupted migration

Keep both the source and the destination. A missing copy or a mismatched owner prevents completion. Check free space and disk locks, then restart once the cause has been resolved. Never run two daemons against the same data directory, including older versions.

An unowned `.creating-<UUID>` directory in the old layout remains pending to protect its contents. Stop the daemon, back up the entire home and verify that no service uses the directory. Only then move it outside the data directory and restart.
