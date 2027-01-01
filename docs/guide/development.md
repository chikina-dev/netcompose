# Mac で編集した HTML をコンテナから配信する

nginx の設定を変えずに、Mac 上のファイルを使ってページを更新してみます。
空のディレクトリに次の `compose.yml` を保存してください。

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

## HTML を用意して nginx を起動する

```sh
mkdir -p public
printf 'Hello from macOS\n' > public/index.html
netcompose up -d
curl "http://127.0.0.1:${WEB_PORT:-8080}/"
```

`Hello from macOS` と返ってきたら、Mac 側で `public/index.html` を書き換えて、もう一度 curl を実行してください。
nginx は同じファイルを読み取るので、イメージを作り直さずに変更を確認できます。
`:ro` を付けているため、コンテナからこのファイルには書き込めません。

8080 番をすでに使っている場合は、起動前に `WEB_PORT` に空いているポート番号を設定します。
試し終えたら `netcompose down` を実行してください。
Mac の `public` ディレクトリは残ります。

## イメージにファイルを含める場合

次はビルド時にファイルを作ります。
別の空ディレクトリに、次の 2 ファイルを保存してください。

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

初回はビルド用の VM が起動します。
`cat` で `ready` と表示されれば、ビルド中に作ったファイルをコンテナから読めています。

```sh
netcompose up --build -d
netcompose exec app cat /message
netcompose down
```

既存のコンテナは、イメージを作り直しても以前の書き込み層を使い続けます。
作り直す場合は必要なファイルを退避してから、`down` と `up` を実行してください。
