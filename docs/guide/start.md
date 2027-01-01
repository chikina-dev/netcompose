# インストールと更新

Apple Silicon 搭載の Mac と macOS 26 以降が必要です。Homebrew 版には CLI と 2 つのデーモンが含まれます。Xcode、Java、Apple の `container` コマンドは不要です。

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

初回は Linux カーネルと初期化用イメージの取得が終わるまで待ちます。ログイン時に自動起動したくない場合は `brew services start netcompose` の代わりに `netcompose system start` を使います。

[Mac と 2 台の VM](./lab) で通信を試せます。

## 更新前の確認

既定の保存場所は `~/Library/Application Support/netcompose` です。デーモンを止めてから、このディレクトリ全体と、必要なホスト共有データを退避してください。`NETCOMPOSE_HOME` を設定している場合はその場所を使います。

```sh
brew services stop netcompose
```

ここで保存領域をバックアップしてから、更新に進みます。

```sh
brew update
brew upgrade netcompose
brew services start netcompose
netcompose system status
```

## v0.1.0 を使用していた場合

初回起動で旧設定 v1・v2、書き込み層、ログ、手動停止状態を移行します。移行先を確認してから旧ファイルを削除します。起動完了前に移行が進むため、旧バイナリだけに戻しても復元できません。旧版へ戻す場合はデーモンを止め、退避した保存領域を旧版と一緒に使ってください。

CLI と両デーモンは同じ配布物で揃えてください。開発途中の保存形式は移行対象外です。移行が止まったときは旧データを消さずに [復旧手順](./recovery) を確認してください。

## アンインストール

```sh
brew services stop netcompose
brew uninstall netcompose
```

保存領域は残ります。
