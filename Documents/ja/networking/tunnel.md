# トンネルモード

ゲストの接続を SOCKS5 プロキシ経由にして、Mac 上のツールで観察またはフィルタするには、`tunnel` モードを使います。それ以外は `nat` と同じように動作し、ゲストから見える内容、制限、仕組みの各セクションはどちらにも当てはまります。

## 有効にする

マシンを停止してから、次を実行します。

```sh
vphone-cli vm config <name> --network tunnel
```

Launchpad では、マシンの Settings… の Network セクションで `tunnel` を選びます。

## 動作を確認する

1. マシンを起動し、起動が完了するまで待ちます。
2. ゲストのアドレスを読み取ります。

   ```sh
   vphone-launchpad-cli guest rpc <name> device.network
   ```

   `en0` に `192.168.127.3`（同じサブネットでほかのマシンが実行中の場合は、`vphone-cli vm network <name> --json` の `leased_ipv4`、たとえば `192.168.127.4`）が表示されるはずです。`fe80::` のアドレスしか表示されない場合は、DHCP がまだ完了していません。数秒待ってからもう一度試してください。
3. ゲストでページを開きます。

   ```sh
   vphone-launchpad-cli guest rpc <name> apps.open_url '{"url":"https://example.com"}'
   ```

4. Mac で、接続が `vphone-hv` に属し、VPN のアドレスを使っていることを確認します。

   ```sh
   lsof -nP -a -i -p "$(pgrep -f 'vphone-hv.*<name>')"
   ```

## ゲストから見える内容

| 項目 | 値 |
| --- | --- |
| ゲストのアドレス | DHCP による `192.168.127.3/24`（ほかのマシンが実行中の場合は `192.168.127.0/24` 上の次の空きアドレス）、または[固定アドレス](addresses.md#固定アドレス) |
| ゲートウェイと DNS | `192.168.127.1`、または固定アドレスのサブネットの最初のアドレス |
| MTU | 1500 |
| DNS | `192.168.127.1` への問い合わせは Mac のリゾルバに送られます |
| ゲートウェイへのその他の接続 | Mac のループバック `127.0.0.1`（TCP と UDP） |

プロキシアプリでは、ゲストはマシンの名前が付いた独立したクライアントとして表示され、アプリのルールがほかのアプリと同じように適用されます。

## ゲストの TCP を SOCKS5 プロキシ経由にする

マシンを停止してから、次を実行します。

```sh
vphone-cli vm config <name> --intercept socks5://host:1080
```

これは `tunnel` モードでのみ有効です。仮想マシンの実行中に `tunnel` に切り替えると現在の設定が使われ、`tunnel` 以外に切り替えると保存済みのインターセプト設定はクリアされます。それ以外は次回の起動時に反映されます。ゲストの各 TCP 接続は、本来の宛先への SOCKS5 CONNECT を使ってプロキシ経由で開かれます。ゲートウェイ宛ての通信は引き続き Mac のループバック（`127.0.0.1`）へ直接接続され、プロキシを経由しません。同じサブネット上で実行中のほかの仮想マシンとの直接通信もローカルのピアスイッチ上を流れ、`--intercept`（および `--intercept-udp`）を経由しません。その経路を閉じるには `--nat-peers off` を指定してください。

QUIC はプロキシが扱わない UDP 上で動くため、QUIC アプリはプロキシを迂回してしまいます。`--intercept-block-quic` を追加するとゲストのポート 443 宛て UDP を破棄し、こうしたアプリをプロキシが扱える TCP にフォールバックさせられます。

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-block-quic
```

`vphone-cli vm info <name>` は、有効なプロキシと QUIC ブロックが有効かどうかを表示します。パスワードはここでも、`vm info --json` と `vm list --json` でも伏せられます。`--no-intercept` はプロキシを外しますが、QUIC ブロックは有効のままです。無効にするには `--no-intercept-block-quic` を使います。

### UDP と DNS

既定ではゲストの UDP はプロキシを経由しません。`--intercept-udp` を追加すると、SOCKS5 UDP ASSOCIATE でプロキシ経由になります。プロキシがこのコマンドに対応している必要があります。ゲストの DNS は、`--intercept-dns <ipv4>` を併せて指定しない限り Mac のリゾルバーを使います。指定すると、DNS はプロキシ経由でそのリゾルバーに送られます。

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-udp --intercept-dns 1.1.1.1
```

どちらのフラグも `tunnel` モードで `--intercept` が必要です。ゲストの UDP フロー 1 つにつき、プロキシのアソシエーションを 1 つ使います。フェイルクローズで動作し、プロキシがアソシエーションを拒否した場合や到達できない場合、データグラムは破棄され、直接ソケットで送られることはありません。有効な場合、`vphone-cli vm info <name>` に `udp` と `dns <ip>` が表示されます。無効にするには `--no-intercept-udp` と `--no-intercept-dns` を使います。`--no-intercept` は両方も解除します。

### 認証情報

ユーザー名とパスワードが必要なプロキシは、それらを URL で受け取ります。パスワードをそのままコマンドラインに書かないでください。`ps` から見え、シェルの履歴にも残り、ディスク上の VM マニフェストにも平文で保存されます。代わりに、`vphone-cli` が VM の起動ごとに解決する `${env:NAME}` トークンで環境から読み込みます。シングルクォートは、シェルによるトークンの展開を防ぎます。

```sh
vphone-cli vm config <name> --intercept 'socks5://user:${env:PROXY_PASS}@host:1080'
```

変数は VM を起動するプロセスの環境から読み込まれるため、`vm config` ではなく `vm launch` に設定してください。パスワードを直接入力するとシェルの履歴に残るため、キーチェーンから取り出します。

```sh
PROXY_PASS="$(security find-generic-password -s <item> -w)" vphone-cli vm launch <name>
```

Launchpad から起動した VM には Launchpad の環境が渡され、この変数はありません。その場合トークンは未定義となり、インターセプトはフェイルクローズします。変数を持つプロセスから VM を起動し直すまで、ゲストの TCP はリセットされます。

## 制限

- **インターネットへの通信は IPv4 のみ。** ゲストには IPv6 のインターネット経路はありません。ただし `--nat-peers off` が設定されていない限り、IPv6 リンクローカル（`fe80::`）やマルチキャストフレーム（mDNS `ff02::fb` を含む）は同じサブネット上の仮想マシン間で直接やり取りできます。
- **Mac や LAN からは、転送したポートとホストリンクを除き外向きのみ。** [ポート転送](port-forwarding.md)で指定したポートおよび[ホストリンク](host-link.md)以外では、Mac や LAN からこのネットワークを通じてゲストに到達することはできませんが、同じサブネット上で実行中のほかの仮想マシン同士は（`--nat-peers off` を指定しない限り）直接通信できます。USB 経由のアクセス（`iproxy`、`ideviceinstaller`）と `vphone.sock` はゲストのネットワークを使わないため、引き続き動作します。ゲストが Mac 自身の usbmuxd に現れるのは、[macOS に接続](../machines/xcode-and-finder.md)している間だけです。それ以外のときは、これらのツールに `USBMUXD_SOCKET_ADDRESS=UNIX:<machine folder>/vphone-usbmuxd.sock` でマシンの usbmuxd を指定してください。このパスは、マシンの実行中に `vphone-cli vm info <name>` が表示します。
- **ping はゲートウェイにしか届きません。** インターネットへの ICMP は転送されないため、TCP と UDP が動作していても、ゲストでの `ping 1.1.1.1` は失敗します。
- **スループットは `vphone-hv` によって制限されます。** すべてのパケットはこのプロセスで処理されます。ダウンロードやビデオは問題なく動作します。

## 仕組み

`nat` と `tunnel` モードでは、ゲストのネットワークカードは `vphone-hv` の内部で実装されます。ゲートウェイとして DHCP、ARP、ping に応答し、ゲストの各 TCP 接続と UDP フローを Mac 上の通常のソケットに変換します。それらのソケットはほかのアプリと同じく Mac のルーティングテーブルに従うため、Mac のデフォルトルートを握っている VPN（WireGuard、Cloudflare WARP、または Surge や Clash などの TUN モードのプロキシアプリ）がそれらを運びます。root 権限も、新しいネットワークインターフェースも、Mac のネットワーク設定の変更も必要ありません。

## 関連項目

- [ネットワーク](overview.md)
- [MAC アドレスと IP アドレス](addresses.md)
- [ポート転送](port-forwarding.md)
