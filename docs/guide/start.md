# インストールと更新

Apple Silicon 搭載の Mac と macOS 26 以降が必要です。
Homebrew でインストールすれば、Xcode、Java、Apple の `container` コマンドを別途用意する必要はありません。

## 初めて使うとき

```sh
brew install chikina-dev/tap/netcompose
brew services start netcompose
netcompose system status
```

初回の起動には少し時間がかかります。
Linux カーネルと、仮想マシンの初期化に使うイメージをダウンロードするためです。
`netcompose system status` で起動を確認したら、[Mac からコンテナに ping を送ってみましょう](./lab)。

`brew services start netcompose` を使うと、次に Mac にログインしたときも自動で起動します。
必要なときだけ起動するには、代わりに `netcompose system start` を実行してください。
この場合は `netcompose system stop` で停止できます。

## Homebrew で更新する

まず、今使っているデーモンを停止します。

```sh
brew services stop netcompose
```

**v0.1.0 から更新する場合は、ここでバックアップを取ってください。**
既定の保存先は `~/Library/Application Support/netcompose` です。
`NETCOMPOSE_HOME` を設定している場合は、そのディレクトリを丸ごとコピーします。
ホストから共有しているファイルは別途バックアップしてください。

```sh
brew update
brew upgrade netcompose
brew services start netcompose
netcompose system status
```

v0.2.0 を初めて起動すると、デーモンが v0.1.0 の設定（形式 v1 と v2）、書き込み層、ログ、手動で停止したかどうかを引き継ぎます。
コピーを確認した旧ファイルから順に削除するため、デーモンの起動途中でエラーが出ても移行は進んでいることがあります。

旧版に戻すには、デーモンを停止してから、旧版のバイナリとバックアップしたデータを一緒に戻します。
CLI と 2 つのデーモンは必ず同じ配布版でそろえてください。
開発中のビルドで作成したデータの移行はサポートしていません。

[移行が途中で止まった場合の対処](./recovery)

## アンインストール

```sh
brew services stop netcompose
brew uninstall netcompose
```

コンテナのデータは保存先に残ります。
