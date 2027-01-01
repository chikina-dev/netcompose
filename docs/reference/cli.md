# コマンド

`netcompose [-f FILE] [-p PROJECT] COMMAND` の順に指定します。`-f` を省くと作業ディレクトリの `compose.yaml`、`compose.yml` の順に探します。サービスを省くと対象のプロジェクト全体を扱います。設定が壊れているときも `-p` だけで保存済みのプロジェクトを指定できます。

| 指定 | 動作 |
|---|---|
| `system start / stop / restart / status` | 管理サービスを操作します。プロジェクト指定は使いません。 |
| `config` | 変数を展開して YAML を表示します。出力に環境変数の値が含まれる場合があります。 |
| `up [-d] [--build] [SERVICE...]` | 依存先とともに起動します。前景ではログを追い、切断すると対象を停止します。 |
| `start / stop / restart [SERVICE...]` | 作成済みのディスクを使って起動、停止、再起動します。 |
| `down [--rmi local/all] [SERVICE...]` | 書き込み層とログを削除します。local は自動生成タグ、all は対象イメージも削除対象にします。 |
| `ps` | 保存済みサービスの状態を表示します。 |
| `interfaces [-q] [--network NAME] [SERVICE...]` | NIC、アドレスを確認します。-q は簡易表示です。 |
| `logs [-f] [SERVICE...]` | ログを読み、-f で追跡します。 |
| `exec [-d] [-i] [-t] [-T] SERVICE COMMAND [ARG...]` | -i で標準入力、-t で端末、-T で端末を無効化。-d は入力と端末を併用できません。 |
| `build [--no-cache] [SERVICE...]` | Dockerfile からビルドします。 |
| `pull [SERVICE...]` | サービスのイメージを取得します。 |
| `images` | ローカルのイメージを一覧表示します。 |
| `image load OCI_DIRECTORY_OR_TAR` | OCI レイアウトまたは tar を読み込みます。 |
| `up -d [--restart POLICY] [--network LINK ...] SERVICE IMAGE [COMMAND...]` | Compose ファイルがない場合の単体起動です。LINK は NAME[,subnet=CIDR][,ip=IPv4][,mac=MAC][,internal] または none。 |
