---
layout: home
hero:
  name: netcompose
  text: Mac とつながる<br>仮想 LAN
  tagline: Compose YAML で Linux コンテナの接続先と固定 IPv4 を指定。Mac のターミナルから、その IP に直接アクセスできます。
  image:
    src: /pair.svg
    alt: 同じ仮想 LAN に参加する Mac と 2 台の Alpine VM
  actions:
    - theme: brand
      text: インストール
      link: /guide/start
    - theme: alt
      text: 2 台をつなぐ
      link: /guide/lab
features:
  - title: 固定 IP と自動割り当て
    details: サーバーの IP を決め、クライアントには空きアドレスを割り当てます。
    link: /reference/network
  - title: 起動前に名前を解決
    details: 共有ネットワークのサービス名を各ゲストの /etc/hosts に反映します。
    link: /architecture/network
  - title: 中断からの復旧
    details: 停止、再起動、削除の途中で何が残り、どう再開するかを確認できます。
    link: /guide/recovery
---
