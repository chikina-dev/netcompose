# プロセスと通信

<Diagram graph="flowchart TD
  CLI[netcompose] -->|Unix socket| D[netcomposed]
  D -->|XPC| N[netcompose-networkd]
  D --> S[(SQLite)]
  D --> R[Apple Containerization]
  N --> V[vmnet]
  R --> G[Linux VM]
  V --- G" />

## Mac 上の 3 つの実行ファイル

- `netcompose` が引数と YAML を読み、設定を解決します。`config` はここで完結します。操作要求は Unix ドメインソケットを通り、対話実行では入出力と切断も伝わります。
- `netcomposed` が保存領域を準備し、既存のプロジェクトを復元します。定期照合を開始した後で、新しい要求の受付を開きます。
- `netcompose-networkd` が仮想ネットワークを確保し、アドレス割り当てと接続を管理します。XPC でネットワークの参照を VM 側に渡します。

## Apple の container との関係

[Apple の container](https://github.com/apple/container) と netcompose は、どちらも [Containerization](https://github.com/apple/containerization) を利用して Mac 上で軽量 VM を実行します。netcompose はライブラリを直接呼び出し、Compose YAML から複数サービスの固定 IP、依存順、停止と復旧を管理します。イメージやプロジェクトの管理先も独立しています。

操作の入口には `up`、`exec`、`down` など、Compose に近いコマンドを用意しています。[対応する YAML](../reference/compose) を確認してください。
