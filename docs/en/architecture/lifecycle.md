# Lifecycle

## From admission to publication

`Application` handles I/O. `Orchestrator` selects targets, resolves conflicts and coordinates multi-service transactions. Owners in `Lifecycle` decide when work is eligible. `Persistence` and `AppleRuntime` implement storage and runtime contracts.

| Owner | Authoritative facts |
|---|---|
| Operation | Original targets, command order and individual outcomes |
| Project | Name bindings, candidates and the commit or withdrawal decision |
| Container | Stop intent, attempts, VM generations and exits |
| Network | Declarations, attachments, leases and return receipts |
| Disk | Physical identity, membership, retirement and reclamation |

`up` freezes the selection including dependencies and stores resolved configuration. Launch checks cover reason, membership, absence of the prior instance, dependencies, storage, network, time and budget. Repeat the checks at reservation and immediately before dispatch. All blockers must clear.

For example, app can use a prepared db within the same transaction. External success waits for the decision and every participant’s receipt. A failure before commitment withdraws candidates. A lost reply after commitment triggers reconciliation of the same transaction. Existing VMs remain distinct from new candidates.

## Stops racing with exits

A newer accepted stop invalidates an undispatched restart. After dispatch, confirm the generation has stopped and prevent a late success from publishing a replacement. Recording an exit is independent of granting a restart.

Foreground execution hands pinned service identities to the log reader. Disconnecting cannot stop a same-name replacement. A quiet stream stays open while a successor can still launch.

## Returning a result

Missing or unconfirmed targets preclude success. Accepted work survives a wait timeout. Shutdown closes admission and dispatch, then checks guest stops, network retirement and outstanding handoffs.
