# netcompose

Apple Silicon Mac で、Compose 形式の YAML から Linux コンテナとネットワークを起動する CLI です。IPv4 アドレスを指定すると、アプリが起動する前にその IP が割り当てられます。MAC アドレスは自動生成されます。

[ドキュメント](https://chikina-dev.github.io/netcompose/) · [English](https://chikina-dev.github.io/netcompose/en/) · [設計原則](https://chikina-dev.github.io/netcompose/philosophy/ownership.html)

## インストール

Apple Silicon 搭載の Mac と macOS 26 以降が必要です。以下の手順では Xcode は不要です。

```sh
brew install chikina-dev/tap/netcompose
```

### 初回の準備

```sh
brew services start netcompose
```

初回起動時に Linux カーネルと VM の初期化用イメージを自動取得します。Dockerfile を初めてビルドするときには BuildKit のイメージも取得します。

ログイン時の自動起動が不要なら、`netcompose system start` で起動できます。`netcompose system status` で稼働状況を確認し、`netcompose system stop` で停止します。

処理が途中で止まった場合は `netcompose system status` で対象と理由を確認できます。[復旧手順](https://chikina-dev.github.io/netcompose/guide/recovery.html) も参照してください。

## 固定 IP で2台をつなぐ

次の内容を `compose.yml` に保存します。サブネットには LAN や VPN などと重ならない範囲を使ってください。

```yaml
name: demo
services:
  server:
    image: alpine:3.22
    command: [sleep, "3600"]
    networks:
      lan:
        ipv4_address: 172.29.231.2
  client:
    image: alpine:3.22
    command: [sleep, "3600"]
    depends_on: [server]
    networks: [lan]

networks:
  lan:
    internal: true
    ipam:
      config:
        - subnet: 172.29.231.0/24
```

```sh
netcompose up -d
netcompose interfaces
ping -c 1 172.29.231.2
netcompose exec client ping -c 1 server
netcompose down
```

`server` は `172.29.231.2`、`client` は空き IP を使います。Mac からは固定 IP に直接アクセスできます。同じ仮想 LAN 上の VM 間ではサービス名も使えます。

## よく使う操作

| コマンド | 用途 |
| --- | --- |
| `netcompose config` | 変数を展開して設定を確認 |
| `netcompose up --build -d` | Dockerfile からビルドして起動 |
| `netcompose ps` | サービスの状態を確認 |
| `netcompose logs -f server` | ログを追跡 |
| `netcompose exec -it client sh` | コンテナ内のシェルを起動 |
| `netcompose stop` / `netcompose start` | 書き込み層を保持して停止・再開 |
| `netcompose down` | VM、書き込み層、ログを削除。共有元とイメージは保持 |

`down` の成功後も旧ディスクの物理削除が残る場合があります。残った処理は `netcompose system status` で確認できます。

設定が変わった場合、`up` は差分を表示します。再作成が必要な場合はデータを退避してから `down` と `up` を実行してください。

## 対応範囲

- `build` はローカルの Dockerfile から `linux/arm64` イメージを作成します。`context`、`dockerfile`、`args`、`target` を指定できます。ベースイメージには認証不要のものを使ってください。
- [ネットワーク](Examples/two-node/compose.yml) は既定で NAT です。`internal: true` でホスト限定、`network_mode: none` で NIC なしになります。
- NIC を有効にすると、同じプロジェクトでネットワークを共有する VM の `/etc/hosts` にサービス名を反映します。アプリの起動前から名前を引けるため、接続先の準備ができているかは別途確認してください。
- `ports` は TCP・UDP を Mac の `127.0.0.1` に公開します。`volumes` ではホストのファイルやディレクトリを共有できます。書き込みを禁止する場合は `:ro` を付けます。[nginx の構成例](Examples/development/compose.yml) では、Mac から `http://127.0.0.1:8080` にアクセスできます。

## 更新と削除

**v0.1.0 からの更新前に** デーモンを停止して保存領域全体をバックアップしてください。初回起動で設定、書き込み層、ログ、手動停止状態を移行し、確認済みの旧ファイルを削除します。旧版に戻すには退避したデータも必要です。[更新手順](https://chikina-dev.github.io/netcompose/guide/start.html) を確認してください。

```sh
brew services stop netcompose
# 保存領域を退避してから更新
brew update
brew upgrade netcompose
brew services start netcompose
```

削除する場合はサービスを停止し、`brew uninstall netcompose` を実行します。`~/Library/Application Support/netcompose` のデータは残ります。

[開発とテスト](CONTRIBUTING.md)
