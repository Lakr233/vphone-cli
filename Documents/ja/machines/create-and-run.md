# 仮想マシンの作成と実行

ターミナルで `vphone-cli` を使って仮想マシンを作成、起動、停止します。Launchpad を使わずに作業する場合、仮想マシンの作成をスクリプト化する場合、処理の一部の段階だけをやり直す場合にこのページを使います。

仮想マシンは `~/.vphone/` に保存されます。すべてのコマンドは `vphone-cli <group> --help` で確認できます。

## 仮想マシンを作成する

iPhone17,3 の復元用 IPSW と、互換性のある PCC/cloudOS の IPSW が必要です。ローカルのパスでも URL でも指定できます。これまでに検証された組み合わせは[互換性](../firmware/compatibility.md)に記載されています。

```sh
vphone-cli host preflight
vphone-cli vm create myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
```

作成は次の段階で進みます：準備、ファームウェアへのパッチ適用、オンラインでの DFU 復元、ホスト側でマウントしての CFW インストール、GUI での初回起動。

- 復元チケットを取得するためにネットワーク接続が必要です。
- `vm create` は `sudo` なしで、あなたのユーザ権限で実行されます。ゲストのディスクを root 権限なしでマウントし、ディスクをアンマウントしたあとで、ゲストのファイルの所有者とモードをイメージに書き戻します。
- 仮想ディスクの標準サイズは 64 GB です。

成功すると、最後に `[+] First boot: vphoned ping succeeded.` と `CFW VM created; vphoned connected. Guest user environment is untouched.` が表示されます。その後、仮想マシンは停止します。

### オプション

| オプション | 効果 |
| --- | --- |
| `--iphone-version`、`--iphone-build` | `--iphone-source` を渡す代わりに、`fw prepare` と同じ方法で `--device`（標準は iPhone17,3）向けの iPhone IPSW を特定します。 |
| `--cloudos-source` を省略 | `fw catalog` が示す、そのリリースに推奨される cloudOS を使います。 |
| `--disk-size` | 仮想ディスクのサイズ（GB、標準は 64）。 |
| `--preset` | パッチプリセットの名前、またはプリセットの plist のパス（標準は `standard`）。各プリセットが適用するパッチは `fw patches` で確認できます。 |
| `--cpu` | CPU コア数（標準は 8）。 |
| `--memory` | メモリ（MB、標準は 8192）。 |
| `--network` | `nat`（標準）、`tunnel`、`none` のいずれか。 |
| `--unlock-at-startup` | `on` または `off`（標準）。 |
| `--no-template` | テンプレートから複製せず、仮想マシンを単独で作成します。 |
| `--skip-first-boot` | 最後の起動を省きます。呼び出し側が自分で仮想マシンを起動する場合に使います。 |
| `--bootstrap roothide` | 初回起動中にパッケージ環境をインストールします。[パッケージ環境](package-environment.md)をご覧ください。 |
| `--krw` | ゲスト内のプログラムがカーネルメモリを読み書きできるようにします（研究用）。iPhone と iPad のみ対応です。[カーネルの読み書き](#カーネルの読み書き)をご覧ください。 |
| `--keep-artifacts` | 準備した大きな復元ツリーを残します。ディスク容量が気になる場合は指定しないでください。 |

`--cpu`、`--memory`、`--network`、`--unlock-at-startup` は、新しい仮想マシンに `vm config` の同じ設定を行います。

### テンプレート

標準では、作成処理は[テンプレート](../storage/templates.md)を作り、そこから仮想マシンを複製します。同じオプションで次に `vm create` を実行すると、復元し直さずにそのテンプレートから複製します。

### パッチとファームウェアの準備

ファームウェアの処理には 1 つのモードしかありません。ブートチェーンとゲストのシステムにパッチを適用し、vphoned をインストールし、ユーザ環境は空のままにします。Sileo、apt、TrollStore、SSH サーバ、VNC サーバはインストールしません。適用するパッチはパッチプリセットで選びます。`vphone-cli fw set-patches` に `--block` または `--allow` を付けると、個々のパッチをオフまたはオンにできます。

パッチを適用する前に、作成処理はファームウェアを準備します。一時的な cloudOS の復元から GPU ドライバを取り出し、vphone600 のコンポーネントを含まない cloudOS の場合は kernelcache を作り直します。[ファームウェアの準備](../firmware/firmware-preparation.md)をご覧ください。1 つのリストから複数のマシンを作成するには、[複数マシンの一括作成](../storage/many-machines.md)をご覧ください。

### カーネルの読み書き

`vm create --krw` はセキュリティ研究のためのものです。[libvmapplekrw](https://github.com/owngoal-dev/libvmapplekrw) をゲストのカーネルにリンクし、そのコマンドと libkrw 用のプラグインをインストールします。

```sh
vmapplekrw info                    # カーネルの位置とスライド
vmapplekrw kr64 <address>          # 64 ビットを読み出す
vmapplekrw kw64 <address> <value>  # 64 ビットを書き込む
```

すでに攻撃者の手に落ちたカーネルを想定したもので、カーネルの保護は一つもオフにしません。保護されたページに書き込むと、実機と同じようにゲストがカーネルパニックを起こします。マップされていないアドレスへのアクセスも同様です。

- `standard`、`experimental`、`minimal` の各プリセットと、`fw catalog` が iPhone または iPad 向けに示すすべての cloudOS で使えます。
- カーネルは、Apple が使ったものと同じツールでリンクする必要があります。Mac にない場合は、初回に約 1 GB をダウンロードします。
- `--krw` を付けた仮想マシンが、付けずに作ったテンプレートから複製されることはありません。その逆もありません。
- ゲスト内のほかのプログラムも使えます。このような仮想マシンに個人的なデータを置かないでください。
- Launchpad で iPhone または iPad の仮想マシンを作成するときは、**新規マシン > 詳細オプション > パッチ > プリセットのオプション** で **Kernel read and write (libvmapplekrw)** をオンにします。

既存の仮想マシンに追加するには、仮想マシンを停止してから次を実行します。

```sh
vphone-cli fw set-patches myphone --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools
vphone-cli cfw update-kernel myphone
vphone-cli cfw update-environment myphone
```

`fw set-patches` は、その仮想マシンの以前の `--allow` と `--block` の指定を置き換えます。残したいものは改めて指定してください。`minimal` プリセットの仮想マシンはこの方法では変更できないため、新しく作成してください。

## 起動と停止

```sh
vphone-cli vm launch myphone  # start the VM window and keep it running
vphone-cli vm launch myphone --detach  # start it in its own session and return once vphoned answers
vphone-cli vm stop myphone    # run from another terminal to stop it
```

`--detach` を付けない `vm launch` は vphoned を待ちません。仮想マシンのウィンドウとメニューには、ホームボタンと電源ボタン、アプリのインストール、ファイルの閲覧の機能があります。`vm launch --headless` は、仮想マシンのウィンドウとメニューバーなしで起動します。

`vm launch --enable-feature phyrw`（および `boot --enable-feature phyrw`）は、その起動に限りオプトインの `HVC #0` 物理メモリインターフェース（`libvmapplephyrw`）を有効にします。ゲストはページテーブル、PPL、SPTM、KTRR を経由せずに物理 RAM と接続済み MMIO レジスタの読み書き、およびカーネル配置メタデータの照会を行えます。既定では無効であり、`config.plist` やパッチマニフェストには保存されず、`--dfu` とは併用できません。ゲスト用ツールは `make -C VPhoneGuestComponents libvmapplephyrw` で必要に応じてビルドできます。

Launchpad では、停止中のマシンのインスペクタにある **一般 > 詳細** で起動前に **物理メモリアクセス** をオンにできます（その起動にのみ有効で、`--enable-feature` に対応するコアバンドルが必要であり、`config.plist` には保存されません）。有効化したあとも、`vmapplephyrw` は自分でビルドしてゲストへコピーして実行する必要があります。

iPhone、iPad、Apple Watch のゲストをデバイスの本体と一緒に表示するには、**デバイス > ディスプレイ > デバイスフレームを表示** を選びます。実機と同じように、本体の角の丸みで画面の四隅が切り取られます。本体のボタンは、旧モデルの iPhone の消音スイッチを除いて使えます。実機のボタンを押し続けるのと同じ長さだけ、マウスで押し続けてください。本体をドラッグするとウィンドウが移動します。

ゲストに入力するには、仮想マシンのウィンドウをクリックして Mac のキーボードを使います。最初のキーを押すと、キーボードを接続した iPhone と同じように、ゲストは画面上のキーボードを隠します。**デバイス > 入力 > ソフトウェアキーボードを切り替え** で再び表示できます。Mac のキーボードをゲストで使わないようにするには、**デバイス > 入力 > ハードウェアキーボードを使用** をオフにして、仮想マシンを再起動します。

`vm launch --detach [--timeout <seconds>]` は仮想マシンを独自のセッションで起動するため、ターミナルを閉じても停止せず、vphoned を待ちます。`pid <n>` と `log <path>` を表示し、仮想マシンの出力を `~/Library/Logs/vphone-launchpad/<name>.log`（デフォルト以外のライブラリでは `<name>-<digest>.log`。起動のたびに切り詰められ、`vphone-launchpad-cli vm log <name>` が読むファイルです）に追記し、その後 `vphoned answered after <n>s` を表示して 0 で終了します。仮想マシンが先に終了した場合、ログにカーネルパニックが表示された場合、または vphoned が応答する前に `--timeout`（デフォルト 300）が過ぎた場合は 1 で終了します。パニックやタイムアウトでは仮想マシンは動作したままになります。`vphone-cli vm stop <name>` で停止してください。すでに使用中のマシンは拒否されて 1 で終了し、`--detach` は `--dfu` と併用できません。

iPhone Duo のゲストには外部ディスプレイを接続できます。**デバイス > ディスプレイ > 外部ディスプレイ** を選んでください。外部ディスプレイには、ゲストの画面か、App が外部ディスプレイ用に用意した内容が表示されます。iOS 27 SDK でビルドした App は、`UISceneAccessory` でその内容を登録する必要があります。iOS 27.2 でのテストでは、登録してもミラーリングされることがよくありました。

次のどの操作でも、ゲストは正常にシステム終了します（vphoned の `system.shutdown`）。

- 仮想マシンのウィンドウを閉じる
- ⌘Q
- `vm stop`
- `vm launch` を実行したターミナルで Control-C

仮想マシンは、ゲストが停止した時点、または停止しない場合は 15 秒後に終了します。DFU 中や起動途中など、vphoned が応答できない状態のゲストは、電源を抜いたときのようにすぐに電源が切られます。Control-C をもう一度押すと、待たずに電源を切ります。

`vm stop` が終了させるのは、そのマシン自身のプロセス `vphone-hv` だけです。サイズを計測中の Launchpad、Spotlight、バックアップツールなど、ディスクを開いているほかのプログラムは、名前が表示されるだけで実行されたままになります。その後 `vm stop` は、マシンのファイル、制御ソケット、起動ロックが解放されるまで約 3 秒待ちます。解放されれば `stopped` と表示して 0 で終了し、まだ使用中のものがあれば標準エラーにそれを表示して 1 で終了します。

## SSH Ramdisk

停止中のマシンを、永続ディスクと SEP を接続したまま独立した SSH Ramdisk（`rd=md0`）で起動し、iOS が動作していない状態で System（`/mnt1`）、Data（`/mnt2`）、Preboot（`/mnt6`）、xART（`/mnt7`）を確認または変更できます。

```sh
vphone-cli vm launch myphone --ramdisk [--ipsw /path/to/Restore.ipsw] [--ssh-port <port>] [--headless] [--detach]
```

- Ramdisk イメージは `~/.vphone/ipsws` 内の一致するローカル IPSW（または `--ipsw` で指定したパス）からオンデマンドで抽出され、`~/.vphone/ramdisks/` にキャッシュされます。
- `--headless` を付けない場合、`vphone-hv` は Ramdisk に接続する内蔵ターミナルウィンドウを開きます。`--detach` を付けると、SSH バナーを待ってから接続コマンドを表示します。
- Launchpad でも **SSH Ramdisk で起動**（`⇧⌘↩`）から同じ手順を実行できます。ローカルに IPSW がない場合は選択パネルが開き、準備完了後に内蔵 SSH ターミナルが表示されます。
- 認証には自動生成された Ed25519 鍵 `~/.vphone/ssh/id_ed25519`（および `~/.ssh/id_*.pub`）が使われ、フォールバックとしてパスワード `alpine` も利用できます。
- Ramdisk シェル内で `mount_filesystems` を実行すると `/mnt1`、`/mnt2`、`/mnt6`、`/mnt7` がマウントされ、`snaputil -l /mnt1` で APFS スナップショットを確認できます。VM を停止する前に `unmount_filesystems` を実行してください。転送されたループバック SSH ポート経由で `scp` と `sftp` の両方を利用できます。

## 制御ソケット

実行中の各仮想マシンには、そのフォルダ内の `vphone.sock`（`~/.vphone/machines/<name>/vphone.sock`）に制御ソケットがあります。1 行の JSON を送ると、1 行の JSON が返ります。複数の接続は並行して処理されます。ウィンドウのない仮想マシンにもこのソケットはあり、その場合 `tap` と `swipe` は vphoned のタッチ注入を通じて行われ、画面の画像はゲストから取得されます。

`tap`、`swipe`、`key`、`screenshot` に加え、`rpc` リクエストで [API リファレンス](../../../Research/vphoned_http_api.md)にある任意の vphoned メソッドを呼び出せます。

```sh
printf '%s\n' '{"t":"rpc","method":"device.info","params":{}}' | nc -U ~/.vphone/machines/myphone/vphone.sock
```

たとえば、`input.key` に `{"name":"cmd+v"}` を渡すとペーストし、`input.type` でテキストを入力します。HTTP と WebSocket でアクセスするには、[自動化 API](automation-api.md) をご覧ください。ゲストのメモリを保存するには `memory.dump` を送ります。[メモリダンプ](memory-dumps.md)をご覧ください。

アプリにメモリ警告を送るには、メモリ警告パッチを適用した iOS 18 以降のゲストで UIKit アプリを開き、**診断 > メモリ警告をシミュレート** を選びます。スクリプトでは、アプリが応答するまで待ってから `vphone-cli vm memory-warning myphone --json` を使うか、`vphone.sock` に `memory.warning` を送ります。応答には警告を処理したアプリの名前が入ります。メモリ負荷は増えず、jetsam も再現しません。iOS 27.2 で動作を確認しました。

## 一時停止と再開

一時停止すると、ゲストはその場で止まります。アプリ、時計、ネットワーク接続は再開するまで待機し、その間 Mac のプロセッサは使われません。ゲストはメモリを保持しますが、それは仮想マシンが動作している間だけです。一時停止した状態は保存されません。

- 仮想マシンのウィンドウで **Device > Pause Guest** を選びます。続けるには **Device > Resume Guest** を選びます。
- ターミナルでは `vphone-cli vm pause myphone` と `vphone-cli vm resume myphone` を使います。
- [制御ソケット](#制御ソケット)では `{"t":"pause"}` と `{"t":"resume"}` を送ります。

ゲストが一時停止している間は、次のようになります。

- 画面が暗くなり、ウィンドウのサブタイトルに「一時停止中」と表示されます。タップ、キー、ポインタはゲストに渡されないため、再開したときに遅れて届く入力はありません。
- `rpc`、`screenshot`、`push` など vphoned を必要とするリクエストは失敗し、ゲストが一時停止中であることを伝えます。
- 一時停止したときにすでに実行中だったリクエスト（ファイルの `push` など）はゲストを待ちます。一時停止が 2 分を超えると失敗するので、再開後にもう一度送ってください。
- [メモリダンプ](memory-dumps.md)は引き続き保存できます。ゲストは一時停止したままで、ダンプには一時停止した時点のゲストが記録されます。

ゲストを再開すると、その時計は再び Mac の時刻に合わせられます。一時停止中の仮想マシンを上記のいずれかの方法で停止すると、まず再開されるため、ゲストは正常にシステム終了します。長い一時停止は、iPhone を長くスリープさせた場合と同じように、ゲストが接続していたサーバのタイムアウトを超えることがあります。

## 各段階を手動で実行する

調査する場合や、ある段階だけをやり直す場合に使います。`restore` が通信している間は、DFU で起動した状態を保ってください。

```sh
vphone-cli vm new myphone
vphone-cli fw prepare myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
vphone-cli fw patch myphone

vphone-cli vm launch myphone --dfu &
vphone-cli restore myphone
vphone-cli vm stop myphone

vphone-cli cfw install myphone
vphone-cli vm launch myphone
```

オンラインの復元では、プロセス内でチケットを取得します。オフラインで復元するには、`vphone-cli restore --help` で `--get-shsh` と `--offline` を確認してください。手動の手順では、`vm create` が行う初回起動の ping チェックは実行されません。

## 関連項目

- [テンプレート](../storage/templates.md)
- [デバイス名と時計](device-name-and-clock.md)
- [ライブラリとバックアップ](../storage/library-and-backups.md)
- [ディスク容量の共有](../storage/sharing-disk-space.md)
