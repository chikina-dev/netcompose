# Distinguishing containers with the same name

Imagine deleting `web`, creating a new `web`, then receiving a delayed exit notice for the first VM. Cleaning up the logs by name alone could delete the replacement’s logs.

At admission, the daemon binds each service name to a container ID. A restart reuses the disk, so the controller also checks a new ID assigned to each VM launch.

## Who records an exit?

An exit observer knows which VM stopped and its exit code. It may not know how many restarts have occurred or whether the user ran `stop` in the meantime. Writing back its entire snapshot could erase the stop.

The observer reports the VM identity and exit code. The component responsible for restart history checks the current stop request and attempt count before deciding what to do. We call the component that makes these decisions the owner of the state.

## Design choices

- Use enums for mutually exclusive outcomes of one attempt.
- Returning an address can fail after the VM stops. Keep separate completion records for independently retryable operations.
- Derive state when reading instead of keeping redundant flags up to date.
- A VM may be replaced or a deadline may expire after reservation. Check conditions again immediately before writing or sending.

If recovery cannot use the regular API, identify the missing condition. A shortcut can make identical states behave differently depending on the entry point. A new type or API should prevent a specific mistake or remove a decision from the caller.
