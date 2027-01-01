# コマンド一覧

プロジェクト名とファイル名は、コマンド名の前に指定します。

```sh
netcompose -f compose.yml -p demo up -d
netcompose -p demo logs -f web
```

最初の `-f` はファイル名の指定です。
2 行目の `-f` は `logs` のオプションで、ログの続きを表示します。

`-f FILE` を省くと、作業ディレクトリの `compose.yaml`、`compose.yml` の順に探します。
設定ファイルが壊れていても、保存済みのコンテナは `-p PROJECT` で指定できます。

## 起動と停止

`[SERVICE...]` にはサービス名を空白区切りで指定します。
省略するとプロジェクト全体に適用されます。

| コマンド | 動作 |
|---|---|
| `config` | 変数を展開した YAML を表示します。環境変数の値が出力に含まれる場合があります。 |
| `up [-d] [--build] [SERVICE...]` | 依存先を含めて起動します。`-d` を省くとログを表示し、端末を切断すると前景で起動したサービスを停止します。 |
| `stop [SERVICE...]` | 書き込み層とログを残して停止します。 |
| `start [SERVICE...]` | 停止したコンテナを同じディスクで起動します。 |
| `restart [SERVICE...]` | コンテナを再起動します。 |
| `down [--rmi MODE] [SERVICE...]` | コンテナ、書き込み層、ログを削除します。`--rmi local` は自動生成したタグ、`--rmi all` は指定したサービスのイメージも削除対象に含めます。 |

## 状態の確認とコンテナ内での操作

| コマンド | 動作 |
|---|---|
| `ps` | サービスの状態を表示します。 |
| `interfaces [-q] [--network NAME] [SERVICE...]` | NIC とアドレスを表示します。`-q` で簡易表示に切り替えます。 |
| `logs [-f] [SERVICE...]` | 保存したログを読みます。`-f` で続きを表示します。 |
| `exec [-d] [-i] [-t] [-T] SERVICE COMMAND [ARG...]` | `-i` で標準入力を接続し、`-t` で端末を割り当てます。`-T` は端末を使いません。`-d` と標準入力や端末は併用できません。 |

## イメージ

| コマンド | 動作 |
|---|---|
| `build [--no-cache] [SERVICE...]` | Dockerfile からビルドします。 |
| `pull [SERVICE...]` | サービスで使うイメージを取得します。 |
| `images` | ローカルのイメージを一覧表示します。 |
| `image load OCI_DIRECTORY_OR_TAR` | OCI 形式のディレクトリまたは tar ファイルを読み込みます。 |

## デーモン

`system` は Mac 上の管理サービスを操作します。
プロジェクト名やファイル名は指定できません。

```sh
netcompose system start
netcompose system status
netcompose system restart
netcompose system stop
```

## Compose ファイルを使わずに起動する

Compose ファイルがないディレクトリでは、次の書式で 1 台だけ起動できます。

```text
netcompose up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]
```

`LINK` は `NAME[,subnet=CIDR][,ip=IPv4][,mac=MAC][,internal]` または `none` です。
`POLICY` には [再起動ポリシー](./restart) を指定します。
