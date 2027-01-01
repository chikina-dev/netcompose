# Compose YAML

対応する Compose 項目を以下に示します。形式の異なる設定を流用するときは、まず `netcompose config` で検証してください。プロジェクト名は `-p`、`COMPOSE_PROJECT_NAME`、`name`、設定ディレクトリの小文字名の順で決まります。変数の展開には設定ファイルと同じ場所の `.env` とプロセス環境を使用します。

| 指定 | 動作 |
|---|---|
| `name, services, networks` | トップレベル。services に最低 1 件必要です。 |
| `image, build` | 少なくとも一方を指定します。build はローカルの context、dockerfile、args、target に対応します。 |
| `pull_policy` | missing、always、never、build。同一イメージに矛盾する方針は指定できません。 |
| `entrypoint, command, init` | イメージの実行設定を上書きします。 |
| `environment, dns` | ゲストの環境変数と DNS サーバーを設定します。 |
| `depends_on` | リスト形式または service_started 条件。アプリの健全性を確認する仕組みは含みません。 |
| `volumes` | ホストからの bind マウント。読み取り専用は :ro または read_only。 |
| `ports` | Mac のループバックに TCP・UDP を公開します。 |
| `networks, network_mode` | 名前付きネットワークへの参加、または none で NIC なしにします。 |
| `restart` | no、always、unless-stopped、on-failure[:N]。 |
