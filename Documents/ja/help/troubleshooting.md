# トラブルシューティング

表示されている症状やエラーメッセージを探し、その下の対処方法に従ってください。ネットワークの問題については[ネットワーク](../networking/overview.md)をご覧ください。

## `host preflight` が失敗する、または仮想マシンが起動しない

vphone は、M2 チップ以降を搭載し macOS 15.2 以降が動作する物理 Mac でのみ動作します。使用している `VPhone.bundle` から事前チェックを実行します。

```sh
vphone-cli host preflight
```

足りないものが表示されます。`vphone-hv` は M1 搭載の Mac や macOS の仮想マシン内では起動しません。M1 では 2.x のリリースを使ってください。[ダウンロード](../get-started/downloads.md#バージョン-2x)をご覧ください。`com.apple.security.hypervisor` エンタイトルメントのない `vphone-hv` は、破損したバンドルか署名し直されたバンドルのものです。バンドルをインストールし直してください。

## `vm create` が vphoned の成功を表示したのに、仮想マシンが実行されていない

これは想定どおりの動作です。作成処理は一時的に GUI で起動し、実際に ping を送って、終了する前にその起動を停止します。使用するには仮想マシンを起動してください。

```sh
vphone-cli vm launch <name>
```

`--detach` を付けると、vphoned が応答した時点でターミナルが戻ります。仮想マシンの出力は `~/Library/Logs/vphone-launchpad/<name>.log`（デフォルトの `~/.vphone/machines` や `VPHONE_LIBRARY_ROOT` ではなく Host Setup で選んだライブラリにある仮想マシンでは `<name>-<digest>.log` になり、その仮想マシンの以前の `<name>.log` は Launchpad が初めて必要としたときに自動的に新しい名前へ移されます）に書き込まれます。仮想マシンが終了・パニックした場合、または `--timeout` 以内に応答しない場合、コマンドは 1 で終了します。パニックやタイムアウトになった仮想マシンは、`vphone-cli vm stop <name>` を実行するまで動作し続けます。

## 「Press home to continue」で止まる

仮想マシンのウィンドウのタイトルバーにあるホームボタンをクリックします。現在の JB の手順では VNC サーバはインストールされません。

## アプリが `EXC_GUARD` / `GUARD_TYPE_MACH_PORT` で終了する

カーネルパッチ `kernel-boot-thread_guard_violation` は、致命的な Mach ポートガードの通知を止めます。このパッチは iOS 16、17、18 ベースでのみ適用されます。iOS 18 ベースでは起動に必要で、そこではすべてのプリセットでオンになっています。ほかのベースでは選択できないため、26.x ベースでこのガードに引っかかるアプリは引き続き終了します。[issue #291](https://github.com/Lakr233/vphone-cli/issues/291) をご覧ください。

## iOS 27.3 で仮想マシンのウィンドウが真っ黒のまま

`VPhone.bundle` 3.2.2 以前は、デフォルトの組み合わせである cloudOS 27.2 上の iOS 27.3 を表示できません。ゲストは動作していて、ゲストのスクリーンショットには画面が写ります。3.3.0 で修正されました。既存のマシンはデータを保ったまま使え、作り直す必要はありません。更新には約 30 秒かかり、10 GB の空きディスク容量が必要です。

Launchpad では、**Update guest environment**（ゲスト環境を更新）をオンにして[マシンを新しいバージョンに移します](../get-started/downloads.md#マシンを新しいシリーズに移す)。マシンがすでに新しいバージョンで動いている場合は、マシンを停止し、メニューから **Update Guest Environment**（ゲスト環境を更新）を選びます。

ターミナルでは、新しいバンドルの `vphone-cli` を使います。

```sh
vphone-cli vm stop myphone
vphone-cli cfw update-environment myphone
vphone-cli vm launch myphone
```

## Mac のキーボードがゲストで反応しない

`VPhone.bundle` 3.0 から 3.2.2 では、すべてのキー入力が失われていました。既存のマシンを上の手順で 3.3.0 に更新してください。それでも反応しない場合は、**デバイス > ハードウェアキーボードを使用** がオンになっているか確認してください。

## 復元または初回起動に失敗する

- 手動の手順では、`restore` が終了するまで仮想マシンを DFU のままにしてください。
- オンラインのチケット要求が Apple に届くことを確認してください。
- 処理全体をやり直す場合は、**新しい名前**で、ツールの詳細を表示する `-v` を付けて `vm create` を再実行してください。
- メモリやディスクに余裕がない場合は、仮想マシンを並行して作成しないでください。
- iPhone の IPSW と PCC イメージを組み合わせる前に、[ファームウェアの互換性](../firmware/compatibility.md)を確認してください。

## ゲストは起動するが、作成中に vphoned が応答しない

初回起動のチェックは 300 秒でタイムアウトします。復元したばかりのゲストは、最初のヘッドレス起動で vphoned を立ち上げないことがあるため、作成処理では GUI で起動します。成功の表示が何を示すかについては、[作成と実行](../machines/create-and-run.md)をご覧ください。

## `Mounting the guest volume … did not finish`

仮想マシンの作成、`cfw install`、`cfw update-environment` は、ディスクイメージからゲストのボリュームをマウントします。macOS はこのイメージをリムーバブルボリュームとして扱うため、VPhone にリムーバブルボリュームへのアクセスを許可していない Mac ではプライバシーの確認を表示し、誰かが応答するまでマウントを止めたままにします。vphone は 120 秒たっても終わらないマウントを停止し、このエラーを報告します。確認で VPhone を許可するか、「システム設定 > プライバシーとセキュリティ > ファイルとフォルダ」で VPhone の「リムーバブルボリューム」をオンにしてから、コマンドをもう一度実行してください。リモートでしか操作しない Mac では、無人で実行する前に、その画面の前か画面共有で一度許可しておいてください。

## Xcode や Instruments でゲストがオフラインと表示される

ゲストがまったく表示されない場合は、先に接続する必要があります。[Xcode と Finder](../machines/xcode-and-finder.md) をご覧ください。

CoreDevice はゲストを有線デバイスとしてペアリングしますが、そのトンネルを維持するのは、いずれかのプログラムがトンネルを使っている間だけです。トンネルがないと、`xcrun xctrace list devices` ではゲストが「Devices Offline」に表示され、`xctrace record --device <UDID>` はデバイスの起動を待ち、約 30 秒であきらめます。Instruments が接続を提案するのはネットワークデバイスだけで、有線デバイスには提案しません。

ゲストの実行中は `vphone-hv` にトンネルを開いたままにさせます。

- 仮想マシンのウィンドウで **Diagnostics > Keep Developer Tunnel Open** を選びます。すぐに適用され、マシンに保存されます。
- または、ターミナルで次を実行します。

  ```sh
  vphone-cli vm config <name> --developer-tunnel on
  ```

  次回の起動から適用されます。`vm info` ではこの設定が `developer tunnel` として表示されます。

vphoned が応答すると、`vphone-hv` はゲストに対して `/usr/bin/devicectl` を実行し、終了するたびに起動し直します。`/usr/bin/devicectl` のない Mac では、仮想マシンのログに `[developer-tunnel]` の行が 1 行表示され、トンネルは維持されません。

この設定のない bundle では、代わりにターミナルからトンネルを維持できます。`vphone-cli vm info <name>` でゲストの UDID を確認し、次のコマンドを実行したままにします。

```sh
/usr/bin/devicectl device notification observe --device <UDID> \
  --name com.vphone.keepalive --session-timeout 3500 --timeout 3600
```

`--session-timeout` は `--timeout` より小さくする必要があります。コマンドは 1 時間で終了するので、そのときにもう一度実行します。

トンネルがつながってから 1 分ほどの間は、`xctrace record --attach` が `Cannot find process matching name` や `Cannot find process for provided pid` で失敗することがあります。少し待ってからやり直してください。

## 関連項目

- [ホストの設定](../get-started/host-setup.md)
- [作成と実行](../machines/create-and-run.md)
- [ファームウェアの互換性](../firmware/compatibility.md)
