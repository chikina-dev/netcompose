# netcompose

[![CI](https://github.com/chikina-dev/netcompose/actions/workflows/ci.yml/badge.svg)](https://github.com/chikina-dev/netcompose/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/chikina-dev/netcompose)](https://github.com/chikina-dev/netcompose/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

日本語 · [English](README.en.md)　|　[ドキュメント](https://chikina-dev.github.io/netcompose/) · [CLI](https://chikina-dev.github.io/netcompose/reference/cli.html) · [構成例](Examples/)

netcompose は、[Apple の `container`](https://github.com/apple/container) と同じように、Mac 上で Linux コンテナを起動する CLI です。
`compose.yml` にサービスごとの固定 IP と接続するネットワークを書いておけば、`netcompose up -d` でまとめて起動できます。

たとえば、2 台の Web サーバーをどちらも 80 番ポートで動かし、Mac から `http://172.29.231.2/` と `http://172.29.231.3/` にアクセスできます。
Mac 側にポート転送を設定する必要はありません。

`container` を使ったことがあれば、ログの表示やシェルの起動も同じ要領です。
`netcompose logs web` でログを読み、`netcompose exec -it web sh` でシェルを開けます。
Apple の `container` コマンドを別途インストールする必要はありません。

## インストール

Apple Silicon 搭載の Mac と macOS 26 以降が必要です。

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

初回起動時に Linux カーネルと初期化用イメージをダウンロードします。
ログイン時の自動起動が不要なら、2 行目の代わりに `netcompose system start` を使ってください。

> [!IMPORTANT]
> v0.1.0 から更新する場合は、先にデーモンを止めて保存先をバックアップしてください。
> 初回起動で旧データの移行が始まります。[更新手順](https://chikina-dev.github.io/netcompose/guide/start.html)

## 固定 IP で nginx を起動する

空のディレクトリに次の `compose.yml` を保存します。
例のサブネットが LAN や VPN と重なる場合は、サブネットと固定 IP を一緒に変更してください。

```yaml
name: demo
services:
  web:
    image: nginx:alpine
    networks:
      lan:
        ipv4_address: 172.29.231.2

networks:
  lan:
    internal: true
    ipam:
      config:
        - subnet: 172.29.231.0/24
```

Mac のターミナルで次のコマンドを実行します。

```sh
netcompose up -d
netcompose interfaces
curl http://172.29.231.2/
```

`curl` で nginx の初期ページが返ってきたら、Mac から仮想 LAN 経由で接続できています。
`internal: true` のネットワークでも、Mac とコンテナの間で通信できます。

試し終えたら `netcompose down` でコンテナと書き込み層、ログを削除します。
データを残して停止するには `netcompose stop` を使い、`netcompose start` で再開します。

## 使い方

- [2 台のコンテナをつないで、サービス名で通信する](https://chikina-dev.github.io/netcompose/guide/lab.html)
- [Mac で編集した HTML を nginx で配信する](https://chikina-dev.github.io/netcompose/guide/development.html)
- [対応する Compose YAML の項目](https://chikina-dev.github.io/netcompose/reference/compose.html)
- [起動やネットワークの問題を調べる](https://chikina-dev.github.io/netcompose/guide/recovery.html)

## Apple の container との関係

どちらも [Apple Containerization](https://github.com/apple/containerization) を使って、コンテナごとに軽量な Linux VM を起動します。
netcompose はイメージとコンテナを独自に管理します。
ネットワークは NAT、ホスト限定、NIC なしから選べるほか、1 台の VM に複数の NIC を接続できます。

## 開発に参加する

[開発ガイド](CONTRIBUTING.md) に、ソースからのビルド方法とテスト手順をまとめています。
不具合の報告には [Issues](https://github.com/chikina-dev/netcompose/issues) を使ってください。
macOS と netcompose のバージョン、再現できる最小の構成、実行したコマンドがあると調査しやすくなります。
環境変数の値や認証情報は伏せてください。

## ライセンス

[MIT](LICENSE) © chikina-dev
