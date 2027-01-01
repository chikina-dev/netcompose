# Commands

Put the file and project name before the command.

```sh
netcompose -f compose.yml -p demo up -d
netcompose -p demo logs -f web
```

The first `-f` selects the file. In the second command, `-f` follows the logs.

Without `-f FILE`, the CLI checks the working directory for `compose.yaml`, then `compose.yml`. Use `-p PROJECT` to select stored containers even if the configuration file is broken.

## Starting and stopping services

Supply space-separated names for `[SERVICE...]` or omit them to operate on the entire project.

| Command | Behavior |
|---|---|
| `config` | Print resolved YAML. The output may contain environment values. |
| `up [-d] [--build] [SERVICE...]` | Start services and their dependencies. Omit `-d` to follow logs and stop foreground services on disconnect. |
| `stop [SERVICE...]` | Stop and keep writable layers and logs. |
| `start [SERVICE...]` | Start stopped containers with their existing disks. |
| `restart [SERVICE...]` | Restart containers. |
| `down [--rmi MODE] [SERVICE...]` | Remove containers, writable layers and logs. Use `--rmi local` for generated tags or `--rmi all` to include the selected services’ images. |

## Inspect and run commands

| Command | Behavior |
|---|---|
| `ps` | Show service states. |
| `interfaces [-q] [--network NAME] [SERVICE...]` | Show interfaces and addresses. Use `-q` for compact output. |
| `logs [-f] [SERVICE...]` | Read stored logs. Use `-f` to follow. |
| `exec [-d] [-i] [-t] [-T] SERVICE COMMAND [ARG...]` | Connect stdin with `-i`, allocate a TTY with `-t` or disable it with `-T`. Detached mode (`-d`) excludes stdin and TTY. |

## Images

| Command | Behavior |
|---|---|
| `build [--no-cache] [SERVICE...]` | Build images from Dockerfiles. |
| `pull [SERVICE...]` | Fetch service images. |
| `images` | List local images. |
| `image load OCI_DIRECTORY_OR_TAR` | Import an OCI directory or tar file. |

## Daemons

`system` controls the macOS service. Omit project names and file paths.

```sh
netcompose system start
netcompose system status
netcompose system restart
netcompose system stop
```

## Start a container without a Compose file

In a directory without a Compose file, use the following syntax to start a single container.

```text
netcompose up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]
```

`LINK` accepts `NAME[,subnet=CIDR][,ip=IPv4][,mac=MAC][,internal]` or `none`. For `POLICY`, see [Restart policies](./restart).
