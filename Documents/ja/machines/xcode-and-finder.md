# Xcode と Finder

実行中のゲストを USB/IP で Mac に接続すると、macOS はケーブルでつないだ iPhone と同じように扱い、Finder、Xcode、`xcrun devicectl list devices` で使えるようになります。ゲストの USB ポートは `vphone-hv` の中にしか存在しないため、接続しなければゲストはこれらに現れません。

Launchpad ではクリックするだけで接続できます。[USB 接続](../launchpad/usb-connection.md)をご覧ください。このページでは、ターミナルでの手順と、どちらの方法にも当てはまることを説明します。

## 必要なもの

- 通常どおり起動したゲスト。DFU モードや復元中には使えません。
- USB/IP クライアント。vphone には含まれていません。vphone でテストしているバージョンである [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0 を使ってください。これは別の開発者による署名済みアプリで、root もカーネル拡張も必要ありません。
- ゲストを接続するときは、Mac のロックを解除しておきます。画面がロックされている間、macOS は Xcode と `devicectl` が使うネットワークインターフェースを設定しません。ゲストが見つからない場合は、Mac のロックを解除し、ゲストの接続を解除してから、もう一度接続してください。
- Xcode からアプリを実行する場合は、ゲストのデベロッパモード。Restricted Execution Mode を適用するゲストでは使えません。[Cryptex](cryptexes.md) をご覧ください。
- `devicectl` や Xcode がデベロッパディスクイメージをマウントできず `0xe800010f` を報告する場合は、`VPhone.bundle` 3.4 以降。新しいバンドルでマシンを起動するだけで十分です。これは iOS 26.6.2 向けの修正です。`ideviceimagemounter` を使う場合は 3.5.1 以降が必要です。iOS 26.4 と 27.3 でテスト済みです。

## ゲストを接続する

1. ゲストの USB デバイスを使えるようにします。コマンドは、ポートとクライアント用のコマンドを表示します。

   ```sh
   vphone-cli vm usbip myphone --state on
   ```

2. 30 秒以内にクライアントを実行し、そのまま動かしておきます。

   ```sh
   /path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p <port> attach --busid 1-1
   ```

3. Finder、Xcode、または `xcrun devicectl manage pair --device <UDID>` に求められたら、ゲストをペアリングします。ゲストのロックを解除し、ゲストの画面で**信頼**をタップします。設定アシスタントの途中のゲストは、確認なしですぐにペアリングされます。

接続を解除するには、Control-C でクライアントを停止するか、`vphone-cli vm usbip myphone --state off` を実行します。`vphone-cli vm usbip myphone` は現在の状態を表示します。

## 接続中の動作

- マシン自身の usbmuxd（`vphone-usbmuxd.sock`）はゲストを切断済みとして報告し、それを通る接続は終了します。`USBMUXD_SOCKET_ADDRESS` を使うツールは、接続を解除すると再びゲストを見つけられます。`vphone.sock` と Launchpad には影響しません。
- iPhone を接続したときと同じように、macOS にゲストの USB ネットワークインターフェースが追加されます。
- ゲストが再起動または停止すると、接続は終了します。ゲストが自動的に再接続されることはありません。

接続したゲストでテストしたのは、Mac の usbmuxd、`devicectl`、`xctrace` です。Finder と Xcode のウィンドウはまだテストしていません。

## セキュリティ

USB/IP にはパスワードがありません。そのため `vphone-hv` は、要求されたときにだけ、`127.0.0.1` のみで、最長 30 秒間、1 つのクライアントだけを待ち受けます。受け付けるのは、同じユーザとして動作するプログラムだけです。

## 関連項目

- [USB 接続](../launchpad/usb-connection.md)
- [作成と実行](create-and-run.md)
- [Xcode や Instruments でゲストがオフラインと表示される](../help/troubleshooting.md#xcode-や-instruments-でゲストがオフラインと表示される)
- [ポート転送](../networking/port-forwarding.md)
