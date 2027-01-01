# Formal verification

## Division of responsibility

Swift types and visibility restrict operations. SQLite transactions and references protect ownership. TLA+ defines the allowed ordering across owners.

| Model | Question |
|---|---|
| Admission | Who can dispatch when admission races revocation? |
| Commit | What survives interruptions around the decision and receipt? |
| Ownership | Who owns a binding or retired disk? |
| Restart | When is an exit recorded and a restart reason consumed? |
| Activation | Can a batch publish or withdraw consistently? |
| Recovery | How do replacements, returns and partial repairs interact? |
| Obligation | Who retains, transfers and settles unfinished work? |
| Dependency | Does work resume after recovery or a lost notification? |

## Two-way checks

TLC checks safety and liveness. A separate exploration exports labeled transitions and outcomes. Swift validates roots, state counts, edges, views and reachability before normalization.

Replay paths selected from the formal model against Swift. In reverse, compare independently generated Swift histories with the specification. Track every candidate consistent with an observation. Never combine fields from different possible states.

## Limits

Liveness depends on fairness assumptions. Distinguish continuously enabled actions from those enabled intermittently. Finite models cannot cover arbitrary inputs or every OS interruption. Files, IPC, VMs and distributed binaries need separate checks.

Generate the required checks from the current revision independently and compare them with observations. This comparison alone cannot detect removal of both a contract and its test. Review design and implementation changes together.

Trace design requirements from entry points including the CLI, recovery and shutdown. Trace callers back from SQL writes and drivers independently, then compare observations for permitted and refused operations. A failure before the target boundary, an unclassified case, an unexpected effect or a missing observation precludes success. Retain run evidence temporarily.
