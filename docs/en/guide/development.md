# Development and builds

## Edit on your Mac and serve from a VM

Save the following as `compose.yml`. The host directory `public` is mounted read-only with `:ro`.

```yaml
name: development

services:
  web:
    image: nginx:alpine
    volumes:
      - ./public:/usr/share/nginx/html:ro
    ports:
      - "127.0.0.1:${WEB_PORT:-8080}:80"

  client:
    image: alpine:3.22
    command: ["sleep", "3600"]
    depends_on: [web]
```

```sh
mkdir -p public
printf 'Hello from macOS\n' > public/index.html
netcompose up -d
curl "http://127.0.0.1:${WEB_PORT:-8080}/"
```

Edit `public/index.html` on your Mac and run curl again. Change `WEB_PORT` before starting if needed. Run `netcompose down` after the experiment.

## Build a Dockerfile

Place this Dockerfile and `compose.yml` in a separate empty directory.

```dockerfile
FROM alpine:3.22
RUN echo ready > /message
CMD ["sleep", "3600"]
```

```yaml
name: local
services:
  app:
    build: .
```

```sh
netcompose up --build -d
netcompose exec app cat /message
netcompose down
```

The first build prepares a dedicated VM. Rebuilding an image leaves existing writable disks intact. If you need to recreate the services, back up the data you need before running `down` and `up`.
