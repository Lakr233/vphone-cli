# Bluetooth HCI トランスポート

ハードウェア Bluetooth はゲストの `bluetoothd` をコントローラに接続します。既定では、Mac に接続した USB Bluetooth ドングルを 1 台の仮想マシンが専有し、スキャン、ペアリング、接続を行います。Mac の内蔵 Bluetooth は使えません。USB では音楽（A2DP）を転送できますが、SCO 音声は転送できません。ゲストが接続するたびに、最初の SCO パケットを破棄した時点で一度だけログを出力します。

ゲストのアプリは転送用のソケットにアクセスできません。USB バックエンドはホストのネットワークに何も公開しません。

iOS 26 以降の iPhone ゲストが必要です。既定ではオフです。USB ドングルの代わりに [TCP 経由でコントローラを使う](#tcp-経由のコントローラを使う)こともできます。

`system-bluetoothd-cfw-btvc_le_connection` と同時に選択することはできません。インストーラはこの組み合わせを拒否するため、不要な方を `fw set-patches` でブロックしてください。

## オンにする

マシンを停止した状態で、トランスポートのパッチを選び、ゲストのディスクに書き込み、ハードウェア Bluetooth をオンにします。

```sh
vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
vphone-cli cfw update-environment myphone
vphone-cli vm config myphone --hardware-bluetooth
```

最後のコマンドの代わりに、`vm create` に `--hardware-bluetooth` を渡すこともできます。

USB を使う場合は、ドングルを接続してマシンを起動します。`vm info myphone` に `hardware bluetooth: on` と表示されます。

## 起動時のドングル選択

マシンの起動前に、`vphone-hv` は USB Bluetooth ドングルを探します。macOS、ドライバ、または別のプロセスが使っているドングルを取ることはありません。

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
> この接続は暗号化されず、ペアリングキーや通話音声が流れることがあります。この Mac 上か、信頼できるネットワーク上のコントローラを使ってください。

コントローラに接続できない場合も、ゲストは Bluetooth なしで起動し、`vphone-hv` は接続を試み続けます。ウインドウでは知らされません。理由は `vm launch` の出力に、`--detach` を付けたときは、パスが表示されるログファイルに書かれます。

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

TCP 経由の H4 転送は、同じ Mac 上の対応する擬似コントローラでのみテストしました。実際のコントローラではテストしていません。通話やヘッドセットのマイクに使う実験的な双方向 H4 SCO（`0x03`）転送は、iOS 26.6.2 で `--bluetooth-tcp` を使った場合のみ動作を確認しました。iOS 27 は未検証です。中継テストでは双方向のパケット転送を確認します。実際の通話音声はゲストの OS ビルド、コントローラ、ヘッドセットにも依存します。

RootCanal を使うには変換アダプタが必要です。`--bluetooth-serial` での SCO 転送は未検証です。USB 接続ではホストが SCO パケットを破棄します。H4 ISO（`0x05`）には引き続き対応していません。

## キャプチャファイル

通信を記録するにはキャプチャをオンにします。次回の起動から有効になります。

```sh
vphone-cli vm config myphone --bluetooth-capture
```

マシンの実行中、`vphone-hv` はゲスト側で HCI パケットを記録し、マシンのフォルダ内の `bluetooth-hci.btsnoop` に書き込みます。Wireshark で開けます。**キャプチャファイルには、ペアリングキーや暗号化キーに加え、通話音声が含まれることがあります。** マシンを起動したユーザーだけが読めます（モード 0600）。ファイルはマシンを起動するたびに新しく作られ、その実行中にゲストが再起動しても続けて追記されます。`--no-bluetooth-capture` でキャプチャをオフにすると、ファイルへの書き込みが止まります。

## オフにする

マシンを停止した状態で、元のパッチに戻し、ゲストに書き込み、ハードウェア Bluetooth をオフにします。

```sh
vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
vphone-cli cfw update-environment myphone
vphone-cli vm config myphone --no-hardware-bluetooth
```

これで純正の `bluetoothd` に戻り、トランスポートのライブラリがゲストから削除されます。

実装については [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md) を参照してください。

## 関連項目

- [仮想マシンの作成と実行](create-and-run.md)
- [パッケージ環境](package-environment.md)
