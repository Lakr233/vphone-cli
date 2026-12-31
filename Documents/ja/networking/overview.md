# ネットワーク

各仮想マシンには 1 つのネットワークモードがあります。このページでは、モードの選び方、実行中の仮想マシンでのモードの切り替え、ネットワークを切断する方法を説明します。このセクションのほかのページでは、トンネルモード、アドレス、ポート転送、名前を扱います。

## ネットワークモード

| モード | ゲストがインターネットに接続する方法 | 使う場面 |
| --- | --- | --- |
| `nat` | `vphone-hv` が Mac 上で開く通常の接続を通じて | 標準です。 |
| [`tunnel`](tunnel.md) | 同じ方法に加えて、ゲストの接続を SOCKS5 プロキシ経由にもできる | Mac 上のツールでゲストの接続を観察またはフィルタする必要がある場合。 |
| `bridged` | ホストのインターフェイスに直接つなぎ、その LAN 上の自分のアドレスを取る | LAN 上の別のコンピュータがゲスト自身のアドレスで届く必要がある場合。 |
| `none` | ネットワークなし: カードは残り、リンクは切断 | ゲストをオフラインのままにする必要がある場合。 |

`nat` と `tunnel` では、ゲストのネットワークカードは `vphone-hv` の内部で実装され、ゲストの接続はほかのアプリと同じように Mac のルーティングテーブルに従います。そのため、Mac 上の VPN やプロキシアプリがその通信を運びます。[仕組み](tunnel.md#仕組み)をご覧ください。

`bridged` では、Launchpad の helper が root で `vphone-vmnet-relay` を起動します。リレーはゲストをホストのインターフェイスにつなぎます（`--bridge-interface` がなければ現在のネットワークサービスの先頭）。`vphone-hv` は権限を上げません。

仮想マシンの実行中は、**機能 → ネットワーク → ネットワークモード** を選んでモードを選べます。ゲストはネットワークデバイスを保ったまま、再起動せずに新しいネットワークへ移ります。選択は次回の起動用にも保存されます。Launchpad または `vm config` で設定したモードは、次回の起動から反映されます。

`none` ではゲストはネットワークカードを保ったままリンクを切ります。`none` ではポート転送も [ホストリンク](host-link.md) も使われず、`nat` または `tunnel` に戻すと再び有効になります。

## モードを選ぶ

Launchpad では：

1. マシンを停止します。
2. `⋯` メニューまたは右クリックメニューから Settings… を選びます。
3. Network セクションでモードを選びます。

New Machine では、Advanced Options でモードを設定します。マシンを 1 台選択している場合、Settings… には Address と Port Forwarding のセクションもあります。

コマンドラインでは：

```sh
vphone-cli vm config <name> --network tunnel
# or through Launchpad
vphone-launchpad-cli exec vm config <name> --network tunnel
```

## 仮想マシン同士の通信

`nat` と `tunnel` モードでは、同じサブネット上で実行中の仮想マシンは `vphone-hv` 内のユーザ空間 L2 スイッチ経由で直接通信できます（Bonjour / mDNS や IPv6 リンクローカル `fe80::` を含む）。仮想 Apple Watch と仮想 iPhone のペアリングはこの経路を使います。DHCP を使用する各マシンにはサブネット上の重複しないアドレス（`192.168.127.3`、`.4`、`.5` など）が自動で割り当てられ、停止時に解放されます。

ほかの仮想マシンから隔離したい場合は無効にできます。

```sh
vphone-cli vm config <name> --nat-peers off   # ほかの仮想マシンから隔離する
vphone-cli vm config <name> --nat-peers on    # 標準
```

Launchpad では、マシンの Settings… の Network セクションにある**ほかのマシンにアクセス**（Reach other machines）です。次回の起動から反映されます。

## 実行中の仮想マシンのネットワークを切断する

`vm network` は実行中の仮想マシンに対して動作します。`--mode` の選択は次回の起動用に保存され、リンクとネットワーク調整の変更は保存されません:

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --mode tunnel # ネットワークモードを切り替え、次回の起動用に保存
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

ゲストからは、リンクが切れて再びつながったように見えます。同じリクエストは、`vphone.sock` でも `{"t":"network"}` に `"link":"down"` または `"link":"up"` を付けて送れます。`"mode":"tunnel"` はモードを切り替えて保存します。

> [!NOTE]
> `vm network --link` とネットワーク調整のオプションは実行中の状態だけを変え、ネットワークモードは変更しません。`vm network --mode` か上記のメニューを使ってください。`vm config` で設定したモードは次回の起動から反映されます。

## ネットワーク調整

実行中の NAT またはトンネル仮想マシンで **機能 → ネットワーク → ネットワーク調整…** を開きます。**機能 → ネットワーク** には **モバイル通信サービス…** とモードの選択肢もあります。設定はその仮想マシンの双方向のイーサネット通信（DNS と DHCP を含む）に適用されます。Mac、ほかの仮想マシン、ゲスト制御ソケットには引き続き到達できます。設定は仮想マシンが停止するまで有効で、ネットワークモードを切り替えると新しいネットワークにも引き継がれます。

```sh
vphone-cli vm network Clementine --profile poor-wifi
vphone-cli vm network Clementine --download 5 --upload 1 --latency 100 --jitter 20
vphone-cli vm network Clementine --inbound-loss 2 --outbound-loss 1
vphone-cli vm network Clementine --json
vphone-cli vm network Clementine --offline
vphone-cli vm network Clementine --online
vphone-cli vm network Clementine --disable-conditioner
vphone-cli vm network Clementine --enable-conditioner
vphone-cli vm network Clementine --reset-conditioner
```

プロファイルを指定すると、すべての制限が置き換わり、オフラインモードが解除されます。個別のオプションはそのプロファイルを上書きするか、現在の制限を更新します。速度は Mbps 単位（0 は無制限）、遅延は片道のミリ秒単位です。`--latency` を個別に上書きするには `--inbound-latency` や `--outbound-latency` を、双方向に同じパケット損失率を指定するには `--loss` を使います。プロファイル ID の一覧は `vm network --help` を参照してください。

`--offline` はリンクを上げたままフレームを破棄します。アダプタのケーブルを抜くには `--link down` を別途使ってください。調整を無効にしても設定値は保持され、リセットするとクリアされます。設定を変更してもキュー内のフレームの配信時刻は維持されますが、切断または無効化するとキューはクリアされます。

Launchpad 経由では `vphone-launchpad-cli exec --bundle <version> vm network Clementine --profile edge` を実行します。自動化クライアントは `vphone.sock` 経由で `{"t":"network.conditioner","settings":{"profile":"edge","enabled":true,"offline":false}}` を送信できます。現在の値を読み取る場合は `settings` を省略します。

## 関連項目

- [オプションのゲスト SOCKS5 サーバ](../../../Addons/SOCKS5/README.md)：NAT のゲストを経由する TCP 接続と UDP データグラム
- [トンネルモード](tunnel.md)：SOCKS5 プロキシを経由するゲストの接続
- [MAC アドレスと IP アドレス](addresses.md)：保存された MAC と固定アドレス
- [ポート転送](port-forwarding.md)：Mac のポートをゲストに転送する
- [ホストリンク](host-link.md)：Mac をゲストのサブネットに参加させる
- [ネットワーク上の名前](names.md)：ゲストの `.local` 名と、ゲスト内での Mac の名前
