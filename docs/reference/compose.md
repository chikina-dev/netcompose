# Compose YAML

プロジェクトの設定は `compose.yml` に書きます。
ほかの環境で使っているファイルを読み込むときは、まず `netcompose config` で、設定と変数の展開結果を確認してください。

## プロジェクト名と環境変数

プロジェクト名を複数の場所で指定した場合は、次のうち最初に見つかった値を使います。

1. コマンドの `-p` オプション
2. 環境変数 `COMPOSE_PROJECT_NAME`
3. YAML の `name`
4. 設定ファイルがあるディレクトリの名前を小文字にしたもの

変数の展開には、設定ファイルと同じ場所にある `.env` と、コマンドを実行したときの環境変数を使います。

## 対応する項目

| 項目 | 指定できる内容 |
|---|---|
| `name, services, networks` | ファイルのトップレベルに記述します。`services` には 1 件以上のサービスが必要です。 |
| `image, build` | どちらか一方、または両方を指定します。`build` にはローカルの `context`、`dockerfile`、`args`、`target` を指定できます。 |
| `pull_policy` | `missing`、`always`、`never`、`build` のいずれか。同じイメージに `always` と `never` を混在させることはできません。 |
| `entrypoint, command, init` | 実行するコマンドや初期化の方法を指定します。 |
| `environment, dns` | コンテナ内の環境変数と DNS サーバーを指定します。 |
| `depends_on` | サービス名のリストか `service_started` 条件を使います。アプリが接続を受け付けるまでは待ちません。 |
| `volumes` | Mac のファイルやディレクトリを共有します。読み取り専用にするには `:ro` または `read_only` を指定します。 |
| `ports` | TCP または UDP のポートを Mac の `127.0.0.1` に公開します。 |
| `networks, network_mode` | 接続するネットワークを選びます。`network_mode: none` なら NIC を付けません。 |
| `restart` | [再起動ポリシー](./restart) を選びます。 |
