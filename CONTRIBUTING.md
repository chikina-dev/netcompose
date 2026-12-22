# netcompose の開発

Apple Silicon Mac、macOS 26 以降、Xcode 26.2 以降を使用します。以下はリポジトリのルートで実行します。

## ビルド

```sh
make build
.build/netcompose/debug/netcompose -f Examples/two-node/compose.yml config
```

SwiftPM の生成物を `.build/netcompose/debug/` にコピーし、仮想化に必要な権限を付けてデーモンを署名します。Homebrew も同じターゲットを `CONFIGURATION=release` で使います。

開発中のデーモンを試す場合は、[初回の準備](README.md#インストール) のうち Apple Container の起動と VM 用イメージの取得だけを行います。Homebrew 版とは別の保存先を使うため、次の2行を両方のターミナルで実行します。

```sh
export PATH="$PWD/.build/netcompose/debug:$PATH"
export NETCOMPOSE_HOME="$HOME/Library/Application Support/netcompose-dev"
```

一方で `netcomposed` を起動し、もう一方で `netcompose` を実行します。デーモンは Ctrl+C で終了します。

## テスト

| コマンド | 対象 |
| --- | --- |
| `make lint` | Swift の書式 |
| `make test` | VM を使わないテスト |
| `make integration` | 専用の一時ディレクトリで VM を使うテスト |

実機テストには起動済みの Apple Container、ローカルの `alpine:3.22`、空きサブネット `172.29.231.0/24` 〜 `172.29.233.0/24` と `172.29.237.0/24` 〜 `172.29.239.0/24` が必要です。Alpine は `container image pull alpine:3.22` で取得できます。

追加の検証は必要なものだけ有効にします。

```sh
NETCOMPOSE_TEST_REGISTRY=1 make integration  # 公開イメージの取得とビルド
NETCOMPOSE_TEST_LAUNCHD=1 make integration   # 一時 LaunchAgent の登録と解除
NETCOMPOSE_TEST_INTERNET=1 make integration  # NAT 経由の外部 TCP 接続
```

## Homebrew

このリポジトリは [Formula](Formula/netcompose.rb) を含む tap です。現在は `main` からの HEAD ビルドに対応します。Formula の変更時はインストール後に `brew test --HEAD chikina-dev/netcompose/netcompose` で設定の読み込みとデーモンの仮想化権限を検査できます。
