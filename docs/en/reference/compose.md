# Compose YAML

Check an existing configuration with `netcompose config` before starting it. Project name precedence is `-p`, `COMPOSE_PROJECT_NAME`, `name`, then the lowercased configuration directory name. Variable substitution uses the adjacent `.env` and process environment.

| Input | Behavior |
|---|---|
| `name, services, networks` | Top-level keys. Provide at least one service. |
| `image, build` | Supply at least one. Build accepts a local context, dockerfile, args and target. |
| `pull_policy` | Choose missing, always, never or build. Conflicting policies for one image are rejected. |
| `entrypoint, command, init` | Override image execution settings. |
| `environment, dns` | Set guest environment values and DNS servers. |
| `depends_on` | List or service_started condition. Application health is checked separately. |
| `volumes` | Host bind mounts. Use :ro or read_only to prevent writes. |
| `ports` | Forward TCP or UDP on the Mac loopback address. |
| `networks, network_mode` | Join named networks or use network_mode set to none for no NIC. |
| `restart` | Use no, always, unless-stopped or on-failure[:N]. |
