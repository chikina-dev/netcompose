# コマンドはどこで動くか

`netcompose config` は、CLI だけで実行できます。
一方、`netcompose up -d` で起動したコンテナは、ターミナルを閉じた後も動き続けます。
VM とネットワークを管理する 2 つのデーモンが Mac 上で動いているためです。

<Diagram graph="flowchart TD
  CLI[netcompose] -->|Unix socket| D[netcomposed]
  D -->|XPC| N[netcompose-networkd]
  D --> S[(SQLite)]
  D --> R[Apple Containerization]
  N --> V[vmnet]
  R --> G[Linux VM]
  V --- G" />

## up を実行すると

1. `netcompose` が引数と YAML を読み、変数を展開した設定を Unix ドメインソケット経由で `netcomposed` に送ります。
2. `netcomposed` は起動するサービスと依存先を決め、必要なネットワークを `netcompose-networkd` に依頼します。
3. `netcompose-networkd` が仮想ネットワークと IP アドレスを確保します。`netcomposed` は XPC 経由で受け取ったネットワークを VM に接続します。

`exec -it` などの対話操作では、CLI は標準入出力を中継し、接続が切れたこともデーモンに伝えます。
`netcomposed` が再起動した場合は、保存したプロジェクトを復元して定期的な状態の確認を始めてから、コマンドを受け付けます。

## Apple の container との関係

[Apple の container](https://github.com/apple/container) と netcompose は、どちらも [Containerization](https://github.com/apple/containerization) を使い、Mac 上で軽量な Linux VM を動かします。

netcompose はこのライブラリを直接呼び出します。
Apple の `container` コマンドをインストールする必要はありません。
イメージとプロジェクトも netcompose が独自に管理します。

`compose.yml` に固定 IP とサービスの依存関係を書いておけば、`up` でまとめて起動し、`down` でまとめて削除できます。
[対応する YAML の項目](../reference/compose) を確認してください。
