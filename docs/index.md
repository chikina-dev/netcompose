---
layout: home
hero:
  name: netcompose
  text: Mac 上のコンテナに<br>固定 IP を割り当てる
  tagline: compose.yml に書いた IP アドレスで、Mac から Linux コンテナに直接接続できます。ポート転送の設定は不要です。
  image:
    src: /pair.svg
    alt: Mac、固定 IP の server、自動割り当ての client が同じ仮想 LAN に接続した図
  actions:
    - theme: brand
      text: インストール
      link: /guide/start
    - theme: alt
      text: Mac から ping を送る
      link: /guide/lab
features:
  - title: 2 台のコンテナをつなぐ
    details: server には 172.29.231.2 を指定します。client からは server という名前でも接続できます。
    link: /guide/lab
  - title: Mac で編集した HTML を配信する
    details: ローカルのディレクトリを nginx にマウントして、ブラウザで変更を確かめます。
    link: /guide/development
  - title: 起動しないときに調べること
    details: IP アドレスの重複やサブネットの競合を、コマンドの出力から調べます。
    link: /guide/recovery
---
