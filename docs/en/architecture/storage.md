# Storage and recovery

## Stored facts

`metadata.db` holds membership, accepted operations, stop intent, retry budgets, network transactions and retirement receipts. Configuration, writable layers and logs live under `containers/<ID>`. A filename alone cannot prove ownership.

Writes verify transaction, generation, target set and deadline. Read back ambiguous commits. Startup and periodic scans reconstruct pending work from its original records. A scan grants no new command order or retry budget.

## stop and down

`stop` keeps the disk for later use. `down` checks VM absence, lease return, declaration release, membership removal and retirement receipts. Physical reclamation can follow under the old ID. A change of physical identity blocks deletion and protects successor disks and shared host paths.

## Importing stored data

Startup reads v0.1.0 files, locks source disks and records migration identities. The importer copies configuration, logs and disks, then checks identity and contents. After committing the database switch it cleans up only files verified against the reread destination.

Interrupted copies resume with the same IDs. Unowned copies and interrupted deletions with insufficient identity evidence remain intact. Unrecognized databases cannot be initialized as empty homes.

## Initialization and resumption

Only an empty store can receive a new schema. If the required tables, constraints or unique launch index differ from the current definitions, startup stops before writing recovery data. Missing current records cannot identify a store as an older format.

Import preserves the manual stop state from v0.1.0. Keep partial copies intact and retry in a fresh staging directory using the same target ID. Match the checkpoint and directory identity even after a move and before registration. Recheck the corresponding destination immediately before deleting each original.

## Unfinished work at shutdown

Status, periodic scans and shutdown use the same ownership records. Report unreadable areas as unknown even when no outstanding items have been confirmed. A failed shutdown handoff precludes a clean exit.

Continue work outside a localized failure. Revalidate ownership before resuming after repair. Once automatic network retries are exhausted, scans, restarts and rejected commands grant no additional sends. Only an accepted explicit request matching the original scope and intent can resume that transaction.

If cleanup of the old files stalls after the database switch, a stop request still applies to the imported disk. Its saved state and the pending cleanup record change in the same transaction. If an import completes during a command that started before the new identities existed, the CLI asks you to repeat the command. The first command cannot launch a newly identified VM.
