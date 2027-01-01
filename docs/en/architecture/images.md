# Images and BuildKit

## Building a local Dockerfile

On the first build the daemon starts a dedicated Linux VM. The builder’s image comes from its own store so preparation never waits on the application catalog lock held by the build.

1. Select targets and group identical recipes.
2. Check for a Linux ARM64 worker and open a fresh gRPC connection and session.
3. Transfer permitted inputs and receive the completed OCI archive in a temporary directory.
4. Validate format and architecture, then publish tags as a group. Both the solve and transfer must succeed.

Later builds reuse the VM. Unexpected exits are matched by generation. Cleanup finishes before a subsequent request starts a replacement. `--no-cache` bypasses the cache for one build. The builder disk survives `down`.

## Context transfer

A Dockerfile-specific ignore file takes precedence over the root `.dockerignore`. Use UTF-8, up to 1 MiB. Supported patterns include `*`, `?`, whole-component `**` and re-inclusion with `!`. Character classes, backslashes, embedded `**` and parent directory components are rejected.

Executable bits, empty directories and symlinks are preserved. Transfer does not follow symlinks to read their contents. Use public base images. Credential forwarding, SSH, secrets and multi-architecture output are unsupported.
