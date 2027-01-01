# Should a lost reply trigger a retry?

During `down`, the management daemon asks the network daemon to return an IP address. No reply arrives. The request might have been lost, or the address might already be free.

The daemon saves the transaction ID and uses it to query the result when communication resumes. If the return succeeded, it records completion. Otherwise it checks whether another send is permitted.

## Handing off work

Two executors can duplicate a return or deletion. Deleting the original record before handing off the work leaves no way to resume after a crash.

Within one database, change both owners in one transaction. Across processes, wait for the recipient to confirm it has accepted responsibility before deleting the sender’s record. While both records exist, only one side may act.

## Test both stopping and resuming

A test that only checks for duplicate sends would pass even if every send were disabled. Start with the same exhausted automatic retry budget and exercise both paths.

1. After communication recovers, periodic scans send nothing. A request that fails before acceptance also leaves the transaction ID, attempt count and reason intact.
2. Once the user’s matching `down` request is accepted, outstanding work can resume. Compare what the peer applied with the record read back after a restart.

Periodic scans of saved records recover work after lost notifications. If the only process holding an observation exits before saving it, recovery of that particular observation cannot be guaranteed.
