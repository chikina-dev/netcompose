# netcompose の開発

Apple Silicon Mac と macOS 26 以降を使用します。CI と配布ビルドは Xcode 27.1 に固定しています。手元のバージョンは `xcodebuild -version` で確認できます。以下はリポジトリのルートで実行します。

## ビルド

```sh
make build
.build/netcompose/debug/netcompose -f Examples/two-node/compose.yml config
```

SwiftPM の生成物を `.build/netcompose/debug/` にコピーし、仮想化に必要な権限を付けてデーモンを署名します。開発版のソースビルドには `brew install --HEAD chikina-dev/tap/netcompose` も使えます。

開発中のデーモンを試す場合は、`container system start` で Apple Container を起動します。Homebrew 版とは別の保存先を使うため、次の2行を両方のターミナルで実行します。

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
| `make check` | 通常テストと、テスト時に生成した実行ファイルの署名・検証 |
| `make integration` | 専用の一時ディレクトリで VM を使うテスト |

CI は Markdown だけの変更を除き、同じブランチや PR に次の push があると古い実行を停止します。SwiftPM のビルド結果は Xcode のビルド番号と `Package.swift`、`Package.resolved` が同じ間は再利用します。テストはキャッシュがあっても実行します。

実機テストには起動済みの Apple Container、ローカルの `alpine:3.22`、空きサブネット `172.29.231.0/24` 〜 `172.29.233.0/24` と `172.29.237.0/24` 〜 `172.29.239.0/24` が必要です。Alpine は `container image pull alpine:3.22` で取得できます。

追加の検証は必要なものだけ有効にします。

```sh
NETCOMPOSE_TEST_REGISTRY=1 make integration  # 初期化用イメージの自動取得・再利用とアプリの取得・ビルド
NETCOMPOSE_TEST_LAUNCHD=1 make integration   # 一時 LaunchAgent の登録と解除
NETCOMPOSE_TEST_INTERNET=1 make integration  # NAT 経由の外部 TCP 接続
```

## リリース

1. `main` の対象コミットで CI が成功していることを確認し、実機テストを実行します。
2. 対象コミットに `vX.Y.Z` 形式のタグを付けて push します。公開済みのタグは再利用しません。
3. [Release](.github/workflows/release.yml) はタグと同じコミットの `main` CI が成功済みなら書式検査と通常テストを省略します。配布用の `make package` は毎回実行し、Apple Silicon 用のアーカイブと SHA-256 を GitHub Releases に公開します。
4. [Homebrew](.github/workflows/homebrew.yml) が公開ファイルを検証し、[専用 tap の Formula](https://github.com/chikina-dev/homebrew-tap/blob/main/Formula/netcompose.rb) を更新します。`brew update` の後、配布版をインストールまたは更新して `brew test chikina-dev/tap/netcompose` で確認します。

CI が実行中、失敗、キャンセルの場合は公開を止めます。成功後に Release を再実行してください。CI の記録がない場合と、手動の再実行で Makefile がタグと異なる場合は、Release 内で書式検査と通常テストを実行します。

`make package` 単体では公開せず、`.build/` に配布物を作ります。現在の署名は Ad Hoc で、Developer ID 署名と Apple の公証は行いません。

公開前にパッケージ作成で失敗した場合は、修正を `main` に入れ、Release の「Run workflow」で `main` と既存のタグを指定します。ソースはそのタグ、Makefile は実行時の `main` を使用します。公開済みのファイルは上書きしません。

公開後に tap の更新だけを再試行する場合は、Homebrew の「Run workflow」で `main` を指定します。最新の安定版を同期します。書き込みには tap 専用の Deploy Key を使い、秘密鍵は本体の Actions Secret `HOMEBREW_TAP_DEPLOY_KEY` に登録します。
