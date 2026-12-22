# netcompose

Apple Silicon Mac で、Compose 形式の YAML から Linux コンテナとネットワークを起動する CLI です。IPv4 アドレスを指定すると、アプリが起動する前にその IP が割り当てられます。MAC アドレスは自動生成されます。

## インストール

Apple Silicon 搭載の Mac と macOS 26 以降が必要です。[Apple Container](https://github.com/apple/container) が未導入なら、先に `brew install container` を実行してください。

Homebrew は [GitHub Releases](https://github.com/chikina-dev/netcompose/releases) のビルド済みバイナリをインストールします。[Formula](Formula/netcompose.rb) を確認してから、このパッケージを信頼するよう設定してください。

```sh
brew tap chikina-dev/netcompose https://github.com/chikina-dev/netcompose.git
brew trust --formula chikina-dev/netcompose/netcompose
brew install chikina-dev/netcompose/netcompose
```

初回は Apple Container を起動して VM 用のイメージを取得します。最後のコマンドで netcompose を起動し、次回のログイン時にも自動で起動するようにします。

```sh
container system start
container image pull ghcr.io/apple/containerization/vminit:0.53.0
brew services start netcompose
```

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
netcompose exec client ping -c 1 server
netcompose down
```

`server` は `172.29.231.2`、`client` は空き IP を使います。両者は同じネットワークに参加しているため、サービス名で通信できます。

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

設定が変わった場合、`up` は差分を表示します。再作成が必要な場合はデータを退避してから `down` と `up` を実行してください。

## 対応範囲

- [ネットワーク](Examples/two-node/compose.yml) は既定で NAT です。`internal: true` でホスト限定、`network_mode: none` で NIC なしになります。サービス名はプロジェクト内でネットワークを共有する VM の `/etc/hosts` に反映します。
- `ports` は TCP・UDP を Mac の `127.0.0.1` に公開します。`volumes` ではホストのファイルやディレクトリを共有できます。書き込みを禁止する場合は `:ro` を付けます。[nginx の構成例](Examples/development/compose.yml) では、Mac から `http://127.0.0.1:8080` にアクセスできます。

netcompose が管理する VM は `netcompose ps` で確認できます。Apple Container の `container ls` とは管理が独立しています。

## 更新と停止

```sh
brew services stop netcompose
brew update
brew upgrade netcompose
brew services start netcompose
```

アンインストールする場合はサービスを停止し、`brew uninstall netcompose` を実行します。データは `~/Library/Application Support/netcompose` に残ります。

[開発とテスト](CONTRIBUTING.md)
