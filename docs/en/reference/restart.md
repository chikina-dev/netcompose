# Restart and status

| restart | Natural exit | Next daemon start |
|---|---|---|
| `"no"` | Stay stopped | Stay stopped |
| `always` | Restart | Reevaluate even after a manual stop |
| `unless-stopped` | Restart | Respect a manual stop |
| `on-failure[:N]` | Retry a confirmed nonzero exit | Starting the daemon alone does not count as a new failure |

`N` limits retries. Zero or an omitted value means unlimited attempts. When launch status is unknown, the previous VM must be confirmed stopped before applying policy.

Manual `stop` suppresses automatic restart in the current daemon. Explicit `start` and `restart` cancel the target’s earlier network retry reservation. A failed `up` can leave an existing retry pending.

Use `netcompose ps` for service state and `netcompose system status` for blocked work and cleanup.
