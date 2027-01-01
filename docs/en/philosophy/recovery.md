# Failures and verification

## At most one executor and at least one record of unfinished work

Suppose a network disconnect is sent and the connection breaks before the reply arrives. A lost reply gives no evidence of whether the disconnect took effect. Query the same transaction ID and keep its record until receipt is confirmed.

Within a database, transfer responsibility atomically. Across processes, confirm receipt before releasing the original record. Even when two records coexist, only one owner can execute conflicting operations.

## When to wait and when to resume

A duplicate-send test must also detect an implementation that disables every send. After automatic retries for removal have run out, observe both cases.

1. Periodic scans and requests that fail before acceptance send nothing. The transaction ID, retry budget and reason remain.
2. Once communication returns and an explicit removal for the same target is accepted, the original transaction can settle. The peer’s applied result agrees with the stored receipt.

Rescan owners after lost notifications or tasks. Resume eligible work when prerequisites recover and report exhausted budgets. Limit isolation according to the trustworthiness of shared records so independent work can proceed.

An observation lost together with the only process holding it cannot be recovered before it has been persisted.
