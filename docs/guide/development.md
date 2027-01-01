# 開発とビルド

## Mac で編集し、VM で配信する

次の例を `compose.yml` に保存します。`public` は Mac 上のディレクトリです。`:ro` を付けるとゲストからの書き込みを防げます。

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

Mac で `public/index.html` を更新し、再度 curl を実行します。ポートが使用中なら起動前に `WEB_PORT` を変更してください。実験が終わったら `netcompose down` で片付けます。

## Dockerfile から作る

空の別ディレクトリに以下の Dockerfile と `compose.yml` を用意します。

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

初回のビルドでは専用 VM を準備します。ビルド済みイメージの更新と、既存の書き込み層の更新は別の操作です。再作成が必要な場合は、必要なデータを退避してから `down` と `up` を実行します。
