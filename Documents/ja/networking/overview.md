# ネットワーク

各仮想マシンには 1 つのネットワークモードがあります。このページでは、モードの選び方と、実行中の仮想マシンのネットワークを切断する方法を説明します。このセクションのほかのページでは、トンネルモード、アドレス、ポート転送、名前を扱います。

## ネットワークモード

| モード | ゲストがインターネットに接続する方法 | 使う場面 |
| --- | --- | --- |
| `nat` | `vphone-hv` が Mac 上で開く通常の接続を通じて | 標準です。 |
| [`tunnel`](tunnel.md) | 同じ方法に加えて、ゲストの接続を SOCKS5 プロキシ経由にもできる | Mac 上のツールでゲストの接続を観察またはフィルタする必要がある場合。 |
| `none` | ネットワークデバイスなし | ゲストをオフラインのままにする必要がある場合。 |

`nat` と `tunnel` では、ゲストのネットワークカードは `vphone-hv` の内部で実装され、ゲストの接続はほかのアプリと同じように Mac のルーティングテーブルに従います。そのため、Mac 上の VPN やプロキシアプリがその通信を運びます。[仕組み](tunnel.md#仕組み)をご覧ください。

モードは仮想マシンの `config.plist` に保存され、仮想マシンの起動時に読み込まれるため、変更は次回の起動から反映されます。2.x で `bridged` に設定したマシンは `nat` で起動し、固定アドレスは LAN のものだったため破棄されます。必要であれば `vm config --ip` で新しいアドレスを設定してください。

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

## 実行中の仮想マシンのネットワークを切断する

`vm network` は実行中の仮想マシンに対して動作し、その操作は何も保存されません。

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

ゲストからは、リンクが切れて再びつながったように見えます。同じリクエストは、`vphone.sock` でも `{"t":"network"}` に `"link":"down"` または `"link":"up"` を付けて送れます。

> [!NOTE]
> 実行中の仮想マシンを別のネットワークに移すことはできません。`vm network` は、仮想マシンが起動時に使っていたネットワークにケーブルをつなぎ直すだけです。モードを変更するには、`vm config` を使って仮想マシンを再起動してください。

## ネットワーク調整

実行中の NAT またはトンネル仮想マシンで **機能 → ネットワーク調整…** を開きます。設定はその仮想マシンの双方向のイーサネット通信（DNS と DHCP を含む）に適用されます。Mac、ほかの仮想マシン、ゲスト制御ソケットには引き続き到達できます。設定は仮想マシンが停止するまで有効です。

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

- [トンネルモード](tunnel.md)：SOCKS5 プロキシを経由するゲストの接続
- [MAC アドレスと IP アドレス](addresses.md)：保存された MAC と固定アドレス
- [ポート転送](port-forwarding.md)：Mac のポートをゲストに転送する
- [ネットワーク上の名前](names.md)：ゲストの `.local` 名と、ゲスト内での Mac の名前
