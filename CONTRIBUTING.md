# netcompose の開発

Apple Silicon Mac と macOS 26 以降が必要です。CI と配布には Xcode 27.1 を使います。以下のコマンドはリポジトリのルートで実行します。

## 開発環境

```sh
make build
export PATH="$PWD/.build/netcompose/debug:$PATH"
export NETCOMPOSE_HOME="$HOME/Library/Application Support/netcompose-dev"
netcompose -f Examples/two-node/compose.yml config
```

ビルドは CLI と 2 つのデーモンを署名し、仮想化権限を検査します。開発用ホームを配布版と分けてください。`netcompose system start` で起動し、再ビルド前には `netcompose system stop` で停止します。

## 検証

```sh
make lint
make test
make tools
make check
```

- `make test` と `swift test` は Java なしで実行できます。VM と形式仕様の照合は含みません。`make regressions` はライフサイクルの回帰条件に絞ります。
- `make tools` は TLA+ Tools 1.8.0 を取得し、SHA-256 を照合します。`make check` には Java が必要です。CI は Temurin 21 を使用します。ローカルでは `JAVA` に実行ファイルを指定できます。
- `make models` は 8 つの仕様を TLC で検査します。`make conformance` は遷移グラフを再生成し、Swift との照合まで実行します。`make check` は検証済みグラフの再利用時も Swift の検査を実行します。
- `make check` では現行ソースだけから必須一覧を単独生成し、テスト側の一覧および実測と照合します。署名と設定例も確認します。CI では検証結果を一時的に保存します。

```sh
export NETCOMPOSE_EVIDENCE="$(mktemp -d "$PWD/.build/verification.XXXXXXXX")"
make check
make check-evidence
unset NETCOMPOSE_EVIDENCE
```

同じ版とツール環境で照合してください。検査ごとに新しい保存先を使います。`coverage.summary` で未生成、未到達、未検査、未分類、失敗、想定外を確認します。同じ実行内の失敗は後の成功で消えません。

## 変更を検査する

設計原則とアーキテクチャを読み、正常時、拒否時、障害からの再開時の観測を決めます。状態、入力、遷移、副作用、契約、復旧の各条件を確認してください。期待値の変更や対象の縮小は合意を取り、根拠は変更のレビューに残します。必須項目とテストが一緒に消える問題は Git の差分から独立に確認します。

```sh
make extended
NETCOMPOSE_EXPLORE_SECONDS=60 NETCOMPOSE_SEED=100 swift test --filter exploreEventOrders
NETCOMPOSE_REPLAY=.build/evidence/100-original.json swift test --filter exploreEventOrders
```

長時間探索と変異試験には `make extended` を使います。再生には実際に記録されたファイルを指定します。SQLite のトリガーによる中断はコミット前の失敗です。コミットをまたぐ経路は子プロセスを終了して検査します。

## 実 VM

```sh
make integration
make integration SUITE=Registry
make integration SUITE=BuildKit
make integration SUITE=LaunchAgent
make integration SUITE=Internet
```

既定は Core です。一時ホームの管理プロセスを強制終了する試験を含みます。インターネット接続と空きサブネット（172.29.231〜233、237〜239、242、246 の各 /24）が必要です。`NETCOMPOSE_TEST_OCI` に Alpine 3.22 の OCI ディレクトリまたは tar を指定できます。

## ドキュメント

```sh
cd docs
npm ci
npm run dev
npm run check
npm run build
```

Node.js 24 を使用します。日本語で確定後に英訳を更新し、使用例とオプションを両言語で照合します。この文書は公式サイトの開発者向けページにも表示されます。

## リリース

1. main の CI と日英のサイト検査を確認します。パッチ更新では既存の操作と保存形式の互換性を維持します。
2. 公開対象のコミットに未使用の `vX.Y.Z` タグを付けて push します。リリースノートには変更点、互換性、更新前の注意事項を書きます。
3. Release は同一コミットと環境の検証結果だけを再利用します。`make package` と `make verify-archive` は毎回実行し、展開後の署名、権限、設定例、Core を照合します。署名はアドホックで、公証は行いません。
4. GitHub Releases のバイナリと SHA-256、Homebrew の専用 tap、GitHub Pages を確認します。`brew test chikina-dev/tap/netcompose` と起動確認まで行います。

失敗時には対象のタグと工程を確認します。公開済みの配布物を上書きしません。tap の更新だけを再試行する場合は Homebrew ワークフローを main で実行します。サイトは最新安定版と同じ仕様を保ち、文書修正時のみ手動で再公開できます。
