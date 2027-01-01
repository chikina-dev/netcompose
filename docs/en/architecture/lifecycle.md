# From startup to shutdown

## Starting db and app together

Suppose you run `netcompose up -d` for a project where `app` depends on `db`. The database may start successfully only for the app to fail. But if the app has to wait for the entire project to become available before using the database, startup can never finish.

Services within the same `up` can use a prepared dependency. The CLI reports success only after the daemon has recorded the outcome for every service. This point is called batch publication. It governs what users see in `ps`, when they can use `exec` and logs, and when host port forwarding opens.

Before commitment a failure rolls back only work prepared for this operation, preserving existing VMs. If a reply goes missing after commitment, the daemon queries the network daemon for the outcome of the same transaction.

## What must be true before launch?

The daemon records the selected services and dependencies and stores the resolved image settings. The launch controller checks eight conditions.

| Condition | Check |
|---|---|
| Reason | Is the start request or scheduled restart still valid? |
| Membership | Does the service still identify the same container? |
| Prior VM | Has the previous user of the disk stopped? |
| Dependencies | Are the dependencies required for this launch available? |
| Storage | Do the files match the recorded disk? |
| Network | Can the VM use all requested interfaces? |
| Time | Has the retry delay elapsed and is the deadline still open? |
| Attempts | Is another attempt allowed? |

Restoring network connectivity alone cannot authorize launch while a prior VM may still own the disk. The controller checks the conditions again when reserving an attempt and immediately before asking the runtime to launch.

## Stopping during a restart

If the stop is accepted first, the previous restart cannot launch a VM. If launch is already underway, the daemon confirms that VM stops. A late success cannot expose it as a new running service. The exit code still belongs in that VM’s history.

## Closing the terminal or daemon

Foreground `up` pins container identities when it attaches to the logs. Disconnecting cannot stop replacements with the same names. A quiet stream stays open while a restart is pending.

Accepted work survives the CLI wait timeout. Exit code 2 indicates a pending operation. Shutdown closes admission and launch, then checks guest stops, network release and the handoff of remaining work.

## Where the code lives

`Application` handles command I/O. `Orchestrator` coordinates service order and conflicts, while `Lifecycle` decides when an operation can run. `Persistence` handles database and file changes. `AppleRuntime` controls the VMs.
