# Mac からコンテナに ping を送る

この例では `server` と `client` という 2 台の Linux コンテナを起動します。
それぞれが独立した仮想マシン（VM）で動き、Mac も同じ仮想 LAN に参加します。

![Mac、server、client が同じ仮想 LAN に接続した図](/pair.svg)

## server に固定 IP を割り当てる

空のディレクトリに次の内容を `compose.yml` として保存してください。
Wi-Fi や VPN で `172.29.231.0/24` を使っている場合は、`subnet` と `ipv4_address` を別の空き範囲に変更します。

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

`server` には `172.29.231.2` を指定しました。
`client` はネットワーク名だけを指定したので、起動時に空いているアドレスが割り当てられます。
`internal: true` にすると、どちらのコンテナもこの LAN を経由してインターネットに出ることはできません。

## 2 台を起動する

```sh
netcompose config
netcompose up -d
netcompose interfaces
```

`config` で設定を確認し、`up -d` でバックグラウンド起動します。
`interfaces` の出力で `server` の IP が `172.29.231.2` になっていることを確認してください。

## Mac からは IP アドレスを使う

Mac のターミナルで実行します。

```sh
ping -c 1 172.29.231.2
```

`172.29.231.2` から応答があれば、Mac と `server` は直接通信できています。
この例では `ports` を一つも設定していません。

## client からはサービス名も使える

```sh
netcompose exec client ping -c 1 server
netcompose exec client cat /etc/hosts
netcompose exec server ip route
```

今度は `client` の中で ping が動きます。
`client` の `/etc/hosts` を見ると、`server` に同じ IP アドレスが割り当てられているのが分かります。
この名前は Mac の DNS には登録されません。

最後のコマンドは `server` の経路表を表示します。

## 使い終わったら

両方のコンテナは 1 時間後に終了します。
書き込み層とログも削除するには、次のコマンドを実行してください。

```sh
netcompose down
```

途中で止めて後から続きを試す場合は、`netcompose stop` で停止し、`netcompose start` で再開できます。
