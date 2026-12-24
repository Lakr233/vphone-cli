# Bluetooth HCI トランスポート

ハードウェア Bluetooth は、ゲストの `bluetoothd` に本物の Bluetooth コントローラを与えます。Mac に接続した USB Bluetooth ドングルを、実行中の 1 台の仮想マシンに渡します。ゲストはそのドングルの無線でスキャン、ペアリング、接続を行います。Mac の内蔵 Bluetooth は使えません。ヘッドセットへの音楽ストリーミング（A2DP）は動作します。通話やヘッドセットのマイクなど、SCO やアイソクロナス接続による音声は扱いません。

ゲスト内の shim は、root で動く `vphoned` だけがアクセスできるゲストのソケットで待ち受けます。`vphone-hv` は `--api-listen` とは無関係にゲストトンネル経由で接続し、ゲストとドングルの間のすべてのパケットを中継します。ゲストのアプリはこのソケットにアクセスできず、ホストのネットワークにも何も公開されません。

iOS 26 以降の iPhone ゲストと、標準的な USB Bluetooth ドングルが必要です。既定ではオフで、使わないゲストには影響しません。

`system-bluetoothd-cfw-btvc_le_connection` と同時に選択することはできません。インストーラはこの組み合わせを拒否するため、不要な方を `fw set-patches` でブロックしてください。

## オンにする

1. マシンのパッチを選びます。競合する Bluetooth パッチをブロックし、このトランスポートを許可します。

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
   ```

2. ゲストのディスクに書き込みます。

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. マシンのハードウェア Bluetooth をオンにします。作成時に `vm create` へ `--hardware-bluetooth` を渡すこともできます。

   ```sh
   vphone-cli vm config myphone --hardware-bluetooth
   ```

ドングルを接続してマシンを起動します。`vm info myphone` に `hardware bluetooth: on` と表示されます。

## 起動時のドングル選択

マシンの起動前に、`vphone-hv` は USB Bluetooth ドングルを探します。USB レジストリを読むだけで、macOS、ドライバ、または別のプロセスが使っているドングルを取ることはありません。

- 空いているドングルが 1 つ：そのドングルで起動します。
- ドングルが複数あり、少なくとも 1 つ空いている：どれを使うかをウインドウで尋ねます。使用中のドングルは表示されますが、選べません。
- ドングルがない、またはすべて使用中：Bluetooth なしで起動するかをウインドウで尋ねます。キャンセルするとマシンは起動しません。

`--headless` で起動したマシンは尋ねません。決まった順序で最初の空いているドングルを使い、ない場合は理由を示して起動に失敗します。

Bluetooth なしで起動するには、`vphone-cli vm config myphone --no-hardware-bluetooth` でオフにします。

## 動作確認済みのアダプタ

| アダプタ | USB ID | Bluetooth | 確認内容 |
| --- | --- | --- | --- |
| UGREEN USB Bluetooth 5.3 アダプタ（Actions コントローラ） | `10d7:b012` | 5.3 | ヘッドセットのスキャン、ペアリング、接続 |
| 汎用 CSR8510 A10 | `0a12:0001` | 4.0 | ヘッドセットのスキャン、ペアリング、接続 |

ほかの標準的な USB Bluetooth ドングルも動作する可能性がありますが、実機のゲストで確認したのはこの 2 つです。

## ドングルを抜いたとき

ドングルを抜くと、ゲストの Bluetooth が止まり、接続が閉じます。同じドングルを挿し直すと、マシンを再起動しなくても、ゲストが再接続したときに再び使われます。

## TCP 経由のコントローラを使う

ドングルの代わりに、TCP 上で H4 を話すコントローラも使えます。上の手順でハードウェア Bluetooth をオンにし、マシンの起動時にコントローラを指定します。

```sh
vphone-cli vm launch myphone --bluetooth-tcp 127.0.0.1:6402
```

このオプションは今回の起動にだけ適用されます。IPv6 アドレスは `[::1]:6402` のように角括弧で囲みます。

> [!WARNING]
> この接続は暗号化されず、ペアリングの鍵も流れます。この Mac 上か、信頼できるネットワーク上のコントローラを使ってください。

コントローラに接続できない場合も、ゲストは Bluetooth なしで起動し、`vphone-hv` は接続を試み続けます。ウインドウでは知らされません。理由は `vm launch` の出力に、`--detach` を付けたときは、パスが表示されるログファイルに書かれます。

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

iOS 27.2 の iPhone ゲストと、同じ Mac 上の擬似コントローラでテストし、パケットが双方向に流れることを確認しました。実物のコントローラではまだテストしていません。RootCanal は、そのままでは使えません。

## キャプチャファイル

通信を記録するにはキャプチャをオンにします。次回の起動から有効になります。

```sh
vphone-cli vm config myphone --bluetooth-capture
```

マシンの実行中、`vphone-hv` はゲストとドングルの間のすべてのパケットを、マシンのフォルダ内の `bluetooth-hci.btsnoop` に書き込みます。Wireshark で開けます。このファイルにはペアリングキーと暗号化キーを含むすべての HCI トラフィックが入るため、マシンを起動したユーザーだけが読めます（モード 0600）。ファイルはマシンを起動するたびに新しく作られ、その実行中にゲストが再起動しても続けて追記されます。キャプチャは `--no-bluetooth-capture` でオフにします。オフのときはファイルを書きません。

## オフにする

1. 元のパッチに戻し、このトランスポートをブロックします。

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
   ```

2. ゲストに書き込みます。

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. ハードウェア Bluetooth をオフにします。

   ```sh
   vphone-cli vm config myphone --no-hardware-bluetooth
   ```

これで純正の `bluetoothd` に戻り、トランスポートのライブラリがゲストから削除されます。

実装については [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md) を参照してください。

## 関連項目

- [仮想マシンの作成と実行](create-and-run.md)
- [パッケージ環境](package-environment.md)
