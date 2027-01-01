# Serve local HTML from a container

Use nginx to serve files you edit on your Mac. Save the following as `compose.yml` in an empty directory.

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

## Create a page and start nginx

```sh
mkdir -p public
printf 'Hello from macOS\n' > public/index.html
netcompose up -d
curl "http://127.0.0.1:${WEB_PORT:-8080}/"
```

After curl returns `Hello from macOS`, edit `public/index.html` on your Mac and run curl again. nginx reads the same file so you can see changes without rebuilding. The `:ro` suffix prevents the guest from modifying the file.

If port 8080 is busy, set `WEB_PORT` before starting. Run `netcompose down` when done. The host directory `public` remains.

## Include a file in an image

To create a file during a build, save these two files in a new directory.

**Dockerfile**

```dockerfile
FROM alpine:3.22
RUN echo ready > /message
CMD ["sleep", "3600"]
```

**compose.yml**

```yaml
name: local
services:
  app:
    build: .
```

The first build starts a builder VM. The `cat` command should print `ready`.

```sh
netcompose up --build -d
netcompose exec app cat /message
netcompose down
```

Rebuilding an image leaves existing writable layers in place. To recreate the containers, back up any necessary data before running `down` and `up`.
