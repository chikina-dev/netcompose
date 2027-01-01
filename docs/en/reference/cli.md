# Commands

Use `netcompose [-f FILE] [-p PROJECT] COMMAND`. Without `-f`, the CLI checks the working directory for `compose.yaml`, then `compose.yml`. Omit service names to address the project. Supply `-p` alone to select stored services even if the Compose file is broken.

| Input | Behavior |
|---|---|
| `system start / stop / restart / status` | Control the management service without project flags. |
| `config` | Print resolved YAML. Environment values may appear in the output. |
| `up [-d] [--build] [SERVICE...]` | Start services and dependencies. Foreground mode follows logs and stops attached services on disconnect. |
| `start / stop / restart [SERVICE...]` | Start, stop or restart using existing disks. |
| `down [--rmi local/all] [SERVICE...]` | Remove writable layers and logs. Pass local for generated tags or all for all targeted images. |
| `ps` | List stored services and their states. |
| `interfaces [-q] [--network NAME] [SERVICE...]` | Show interfaces and addresses. Use -q for compact output. |
| `logs [-f] [SERVICE...]` | Read logs, optionally following with -f. |
| `exec [-d] [-i] [-t] [-T] SERVICE COMMAND [ARG...]` | Use -i for stdin, -t for a terminal or -T to disable it. Detached mode (-d) excludes stdin and TTY. |
| `build [--no-cache] [SERVICE...]` | Build from Dockerfiles. |
| `pull [SERVICE...]` | Pull service images. |
| `images` | List local images. |
| `image load OCI_DIRECTORY_OR_TAR` | Load an OCI directory or tar archive. |
| `up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]` | Standalone form when no Compose file exists. LINK accepts NAME[,subnet=CIDR][,ip=IPv4][,mac=MAC][,internal] or none. |
