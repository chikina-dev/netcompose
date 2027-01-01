# Mac と 2 台の VM

Mac のターミナルからサーバーに直接 ping し、もう一台の VM からは同じサーバーに名前で接続します。`ports` の指定は不要です。

![Mac と 2 台の VM が同じ lan に接続する構成](/pair.svg)

## 設定を用意する

空のディレクトリに次の `compose.yml` を保存します。例のサブネットが Wi-Fi、VPN、ほかの仮想ネットワークと重なる場合は、サブネットと固定 IP を一緒に変更してください。

```yaml
name: pair
x-common: &base
  image: alpine:3.22
  command: ["sleep", "3600"]
services:
  client:
    <<: *base
    networks: [lan]
    environment:
      MESSAGE: ${MESSAGE:-hello}
    depends_on: [server]
  server:
    <<: *base
    networks:
      lan:
        ipv4_address: 172.29.231.2
networks:
  lan:
    internal: true
    ipam:
      config:
        - subnet: 172.29.231.0/24
```

## 接続を確かめる

```sh
netcompose config
netcompose up -d
netcompose interfaces
ping -c 1 172.29.231.2
netcompose exec client ping -c 1 server
netcompose exec server ip route
```

1. `config` で展開した設定を読みます。ここでは VM は起動しません。
2. `interfaces` で server の固定 IP と client の自動割り当てを確認します。
3. 最初の ping は Mac から仮想 LAN を通ります。次の ping は client の `/etc/hosts` にある server の行を使います。Mac の DNS にサービス名は登録されません。
4. `ip route` はゲスト内の経路を表示します。両サービスは 1 時間後に自然終了します。

## 片付ける

```sh
netcompose down
```

`down` でこのプロジェクトの書き込み層とログが消えます。後で再開するなら `stop` と `start` を使います。
