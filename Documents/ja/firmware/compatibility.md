# ファームウェアの互換性

どのゲストファームウェアと cloudOS の組み合わせで起動が確認されているかをまとめています。新しいマシンのリリースを選ぶ前や、作成に失敗してその組み合わせがテストされたことがあるかを知りたい場合にご覧ください。現在のバンドルでの結果だけを見るには、[3.x での結果](#3x-での結果)をご覧ください。

現在のカタログでこの Mac に提供されるものを確認するには、次を実行します。

```sh
vphone-cli fw catalog
```

## テスト済みの環境

ネイティブの JB パイプラインで最初から最後まで実行した記録です。日付のない行と、2026-12-19 より前の日付の行は、3.0 より前の結果です。当時のほかの結果は[レガシーのファームウェアテスト結果](../legacy/firmware-results.md)にあります。

| 検証 | iPhone 復元用 IPSW | PCC/cloudOS IPSW | 確認された結果 |
| --- | --- | --- | --- |
| PR #486 | `17,3_26.6.2_23G90` | `26.4-23E5207q` | JB パッチ、復元、CFW、起動、vphoned の ping |
| PR #486 | `17,3_27.0_24A435` | `26.4-23E5207q` | JB パッチ、復元、CFW、起動、vphoned の ping |
| Launchpad CLI | `17,3_27.3_24C69` | `27.2-24B115` | standard プリセット（2026-12-16）：cloudOS 27.2 シードカーネル上の kernelcache ミックス、復元、CFW、セットアップ、起動、vphoned。ホーム画面、設定、Safari、SplashBoard の `type 16` `.ktx` 読み取りを、ゲストのスクリーンショットだけで確認（`26.4-23E5207q` 上でも `dyld-boot-iomfb_swapend` および `system-backboardd-boot-wirelessperception_lookup` と併用して確認） |
| Launchpad CLI | `17,3_27.0.1_24A446` | `27.2-24B115` | standard プリセット（2026-12-01）：cloudOS 27.2 シードカーネル上の kernelcache ミックス、復元、CFW、起動、vphoned。556 件の type 16 ファイルを開き SplashBoard スナップショットを `files.read` で読み取り。standard プリセットのみ |
| 研究用ボード | `17,3_26.6_23G71` | `26.6-23G71` | CLI から standard と Minimal プリセット、Launchpad から standard（2026-10-20）：デバイスツリーと SEP の変換、kernelcache ミックス、復元、CFW、起動、vphoned の ping |
| 研究用ボード | `17,3_26.5_23F77` | `26.5-23F75` | CLI から standard プリセット（2026-10-20）：一時的な cloudOS の復元から GPU ドライバ、kernelcache ミックス、復元、CFW、起動、vphoned の ping |
| 研究用ボード | `17,3_26.4_23E246` | `26.4-23E244` | CLI から standard プリセット（2026-10-20）：一時的な cloudOS の復元から GPU ドライバ、kernelcache ミックス、復元、CFW、起動、vphoned の ping |
| 研究用ボード | `Apple_Vision_Pro_27.2.1_24N124` | `27.2-24B115` | CLI から `visionos` プリセット（2026-12-23）：cloudOS 27.2 カーネル上の kernelcache ミックス、復元、CFW、起動、vphoned。VM ウインドウにホームビューが表示され、「設定」でのクリックとドラッグによるスクロールが可能。cloudOS 26.4 ではウインドウに何も表示されません |
| 研究用ボード | `Watch7,18_27.2_24S116` | `27.2-24B115` | Launchpad の CLI から `watchos` プリセット（2026-11-24）：cloudOS 27.2 カーネル上の Watch の kernelcache ミックス、復元、CFW、起動、vphoned の ping |
| 研究用ボード | `Watch7,18_26.4_23T240` | `26.4-23E244` | CLI と Launchpad から `watchos` プリセット（2026-10-20）：Watch の kernelcache ミックス、復元、起動、vphoned の ping |
| 研究用ボード | `11,6_18.7.2_22H124` | `18.7.2-22H43` | CLI から Minimal プリセット（2026-10-21）：一時的な cloudOS の復元から GPU ドライバ、macOS 15.6.1 の kmutil で ssh 経由でリンクした iOS 18 の kernelcache ミックス、復元、起動、vphoned の ping。画面、ロック画面、ロック解除、ホームへのスワイプを確認。2026-12-23 に macOS 27.3.1 のホストでも確認：`vphone-cli` が macOS 15.6.1 の kmutil を自分で取得し、ssh なしでミックスをリンク、復元、起動、vphoned。設定アシスタント、「設定」、Safari を確認 |
| 研究用ボード | `11,6_18.1_22B83` | `18.1-22B83` | CLI から Minimal プリセット（2026-10-21）：一時的な cloudOS の復元から GPU ドライバ、macOS 15.6.1 の kmutil で ssh 経由でリンクした kernelcache ミックス、復元、起動、vphoned。「こんにちは」画面、ロック画面、ロック解除、ホームへのスワイプを確認 |
| 研究用ボード | `11,6_18.5_22F76` | `18.5-22F76` | CLI から Minimal プリセット（2026-10-21）：一時的な cloudOS の復元から GPU ドライバ、macOS 15.6.1 の kmutil で ssh 経由でリンクした kernelcache ミックス、復元、起動、vphoned。ロック画面、ロック解除、ホームへのスワイプを確認 |
| 研究用ボード | `11,6_18.6_22G86` | `18.6-22G86` | Launchpad の CLI から standard プリセット（2026-10-24）：kernelcache ミックス（キャッシュ済み）、復元、CFW、起動、vphoned、「こんにちは」画面。2 つの Frida パッチを許可した状態で Frida 17.24.3 の attach、spawn、Interceptor、Stalker |

### どの cloudOS を使うか

`fw catalog` がそのリリースに推奨する cloudOS を使ってください。

| ゲストのリリース | cloudOS |
| --- | --- |
| iOS 18.6.2、26.0、26.1 | 26.1 |
| iOS 26.2 | 26.2 |
| iOS 26.3 | 26.3 |
| iOS 26.4 以降と、ほかのほとんどのゲスト | 26.4 ベータ（`26.4-23E5207q`） |
| iPhone17,3 の iOS 27.0 以降（27.0 のベータと RC を除く） | 27.2（`27.2-24B115`） |
| 27.2 以降の Apple Vision Pro と Apple Watch | 27.2（`27.2-24B115`） |
| watchOS 26（26.4 以降）の Apple Watch | 26.4（`26.4-23E244`） |
| HomePod ソフトウェア 26.5 | 26.5（`26.5-23F75`） |
| iPhone11,6 | そのリリース自身の cloudOS |

26.4 ベータは `vphone600ap` を含む最新の cloudOS です。`vphone600ap` は、ゲストのカーネル、SEP、デバイスツリーの元になるアイデンティティです。`vphone-cli` 以外に何も必要としません。次の 3 つのゲストでは、代わりに 27.2 が必要です。

- iOS 27 は、SplashBoard スナップショットなどの decmpfs `type 16`（LZ4）ファイルを書き込みますが、26.4 カーネルではこれらを開けません（`EIO`）。26.4 カーネル上で構築した iPhone17,3 でこれらを読み取るには、作り直す必要があります。
- visionOS 27.2 の Apple Vision Pro は、cloudOS 26.4 ではウインドウに何も表示されません。
- Apple Watch は watchOS の kext で作り直したカーネルでしか起動しません。レシピがあるのは cloudOS 26.4（23E244）と 27.2 のカーネルです。それ以降の watchOS は、同じメジャーバージョンで最新のものを使います。

それ以降の cloudOS には PCC のボードと `vresearch101ap` しかありません。`SupportedProductTypes` から `iPhone99,11` がなくなり、`kernelcache.*.vphone600`、`sep-firmware.vphone600`、`DeviceTree.vphone600ap` もありません。このような cloudOS では、研究用ボード（Research Board パッチセット）が代わりを務めます。

- `fw patch` は、研究用ボードのデバイスツリーと SEP を vphone600 のものに変換し、その kernelcache 用のレシピに従って、vphone600 の仮想化 kext を加えて kernelcache を作り直します。
- KDK の展開とリンクはどちらもあなたのユーザ権限で実行され、リンクにはその kernelcache のビルドに使われた kmutil を使います（`vphone-cli fw kernelcache`）。[kernelcache のレシピ](../../../VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes/README.md)と[ファームウェアの準備](firmware-preparation.md)をご覧ください。
- `fw prepare` は、どのレシピにも該当しない cloudOS を拒否します。
- `fw catalog` は iPhone のリリース自身の cloudOS（そのリリースより新しくなく、レシピがある最新のもの）を推奨の cloudOS と並べて表示し、Launchpad では **Firmware** でそれを選べます。

iOS / iPadOS 27 以降の Minimal プリセットは、cloudOS 26 のカーネルでは動作しません。`fw prepare` と `fw patch` はこの組み合わせを拒否します。カタログにリリース自身の cloudOS がある場合（iPhone、iOS 27.2 以降）は Launchpad がそれを使い、ない場合は standard プリセットしか使えないことを New Machine が警告します。`vphone-cli vm create` は推奨の cloudOS のままで、リリース自身の cloudOS がある場合は拒否メッセージがそれを示します。

| cloudOS | `vresearch101ap` | `vphone600ap` | kernelcache のレシピ |
| --- | --- | --- | --- |
| `26.4-23E5207q`（ベータ） | あり | あり | 不要 |
| `26.4-23E244` | あり | なし | あり |
| `26.4.1-23E254` | あり | なし | なし |
| `26.5-23F75` | あり | なし | あり |
| `26.5.2-23F83` | あり | なし | なし |
| `26.6-23G71` | あり | なし | あり |
| `26.6.1-23G82` | あり | なし | なし |
| `26.7-23H20` | あり | なし | あり |
| `27.2-24B115` | あり | なし | あり |

cloudOS 26.7 は動作しません。最後に試したときは、CFW パッチ `_vm_fault_enter_prepare` がそのカーネルで適用箇所を見つけられませんでした。起動したことはありません。

### iOS 18 ゲスト

iOS 18.1〜18.7.2 は、それぞれのリリースに対応する cloudOS 上で、iPhone XS ファミリーの IPSW のユーザランドを使って動作します。

- `vm create --device iPhone11,6` で作成します。既定のプリセットは Minimal です。`--preset standard` は 18.6 で確認済みです。
- `fw catalog --device iPhone11,6` でリリースの一覧を表示できます。
- これらのカーネルは kernel-first で、どの macOS 上でも macOS 15 の kmutil でリンクします（[ファームウェアの準備](firmware-preparation.md#ミックスをリンクする-kmutil)をご覧ください）。
- Launchpad では iPhone XS Max として表示されます。

18.7.2 は 3.x で起動を確認済みです。ほかのリリースを最後に確認したのは 2.x です。

### iPhone17,3 の iOS 27.3

iOS 27.3 は各フレームをより大きな構造体でディスプレイドライバに渡しますが、cloudOS 27.2 のカーネルはこれを拒否します。`VPhone.bundle` 3.3.0 以降はすべてのフレームを変換します。ゲスト環境がそれより古いマシンでは、更新するまでウィンドウが真っ黒になります。[トラブルシューティング](../help/troubleshooting.md#ios-273-で仮想マシンのウィンドウが真っ黒のまま)をご覧ください。

iOS 27.3.1 も同じ構造体を使い、3.4.6 で実行済みです。27.4 ベータも動作するはずですが、まだ実行していません。

watchOS、tvOS、visionOS、HomePod ソフトウェア、HomeView の 27.3.1 もこの構造体を使います。`VPhone.bundle` 3.4.6 以降は、これらのフレームも、`minimal` プリセットのフレームも変換します。Apple Watch のマシンと `minimal` のマシンでは、作り直したときにだけ有効になります。ゲスト環境を更新しても、システムファイルは変わりません。

### cloudOS 27.2 の iPhone19 モデル

ゲスト環境が `VPhone.bundle` 3.3.2 以前のものである場合、cloudOS 27.2 の iPhone19 モデルは Apple ロゴのまま止まり、calaccessd などのシステムサービスがクラッシュを繰り返します。3.3.3 以降でゲスト環境を更新してください。マシンのデータは残ります。推奨の cloudOS 26.4 ベータではこの問題は起きません。

iOS 27.2 の iPhone19,4 で確認しました。ほかの iPhone19 モデルは、修正後にはまだ実行していません。

## 3.x での結果

各バージョンのリリースノートに基づきます。3.3.3 と 3.4.0 は、M4 と M1 を搭載した macOS 27.3.1 の Mac で実行しました。3.4.6 は、M4 を搭載した macOS 27.3.1 の Mac で実行しました。いずれも macOS 26 以前ではテストしていません。

| ゲスト | リリース | 最後に実行したバージョン |
| --- | --- | --- |
| iPhone17,3 | cloudOS 27.2 上の iOS 27.3.1 | 3.4.6 |
| iPhone17,3 | iOS 26.6.2 | 3.4.6 |
| iPhone19,4（iPhone Duo） | iOS 27.3.1 | 3.4.6 |
| iPhone19,4（iPhone Duo） | cloudOS 27.2 上の iOS 27.2 | 3.4.0 |
| iPhone19,4（iPhone Duo） | cloudOS 26.4 上の iOS 27.1 | 3.3.3 |
| iPhone17,2 | iOS 26.5 | 3.3.3 |
| iPhone（モデルの記録なし） | iOS 18.6.2、27.0.1、27.2 | 3.3.2 |
| iPad（iPad16,1） | iPadOS 27.3.1 | 3.4.6 |
| Apple TV 4K | tvOS 26.6 | 3.4.0 |
| Apple TV 4K（AppleTV14,1） | tvOS 27.3.1 | 3.4.6 |
| Apple TV HD（AppleTV5,3） | tvOS 26.6.1 | 3.4.6 |
| HomePod mini（AudioAccessory5,1） | HomePod ソフトウェア 27.3.1 | 3.4.6 |
| HomeView（HomeAccessory17,1） | 27.3.1、セットアップは省略 | 3.4.6 |
| Apple Watch（Watch7,18） | cloudOS 27.2 上の watchOS 27.3.1、ペアリング画面まで | 3.4.6 |
| Apple Vision Pro | cloudOS 27.2 上の visionOS 27.3.1 | 3.4.6 |

## その他の iPhone モデル

iPhone17,3 以外のモデルについては[その他の iPhone モデル](iphone-models.md)をご覧ください。次のモデルを最後に確認したのは [2.x](../legacy/firmware-results.md#その他の-iphone-モデル)で、cloudOS は `26.4-23E5207q` です。3.x で実行した記録はありません。

- iOS 26.6.2 の iPhone18,1（iPhone 17 Pro）
- iOS 27.0.1 の iPhone18,2（iPhone 17 Pro Max）
- iOS 27.0.1 の iPhone19,2（iPhone 18 Pro）

### iOS 27 の iPhone18,1 と iPhone18,2

これらには `kernel-boot-shared_region_size` パッチが必要です（[issue #596](https://github.com/Lakr233/vphone-cli/issues/596)、27.0 と 27.0.1）。iOS 27 ベースでは `standard` プリセットでオンになります。これらの dyld 共有キャッシュは cloudOS 26.4 のカーネルの共有領域より大きく、このパッチがその領域を広げます。

パッチがない場合、`cfw install` はそのようなキャッシュを拒否します。launchd が `Library not loaded: /usr/lib/libSystem.B.dylib` でパニックするゲストを残さないためです。パッチをオンのままにするか、iOS 27 には iPhone17,3 を、これらのデバイスでは iOS 26 を使ってください。

## iPadOS

iPad ゲストについては [iPadOS ゲスト](ipados.md)をご覧ください。iPadOS 27.0.1 は 3.4.0 で、27.3.1 は 3.4.6 で実行済みです。cloudOS `26.4-23E5207q` 上の iPadOS 26.6.2 の iPad16,1 を最後に確認したのは [2.x](../legacy/firmware-results.md#ipados) です。

## Apple TV、HomePod、HomeView

tvOS 27.0（24J361）、tvOS 27.2 ベータ（24K120）、tvOS 27.3.1（24K330）、HomeView ソフトウェア 27.2（24V514）の OTA はペイロードを LZRAVEN で圧縮しており、これを展開できるのは macOS 27 だけです。古い Mac では `fw catalog` がこれらを除外し、指定しても何もダウンロードされないうちに拒否されます。その場合の `AppleTV14,1` の標準は tvOS 26.6 です。HomePod ソフトウェアと 27.3 以降の HomeView ソフトウェアは IPSW で提供されるため、この制限はありません。

Apple TV 4K（第 4 世代）、`AppleTV18,1` / `J265AP` は、立ち上げ作業用としてのみ、tvOS 27.2 ベータと tvOS 27.3.1 で利用できます。macOS 27 と `tvos-4k` プリセットが必要です。最後に確認したのは 2.x で、言語選択画面まで起動しましたが、セットアップは完了していません。[立ち上げの記録](../../../Research/Firmware/tvos_support/apple-tv-4k.md)をご覧ください。

27.0 の HomePod mini や watchOS 26.4 の Watch7,18 など、以前のリリースを最後に確認したのは [2.x](../legacy/firmware-results.md#macos-2662-のホスト) です。

すべてのパッチとその適用先の一覧は、[パッチ一覧](../../../Research/0_binary_patch_comparison.md)をご覧ください。

## 関連項目

- [ファームウェアの準備](firmware-preparation.md)
- [その他の iPhone モデル](iphone-models.md)
- [iPadOS ゲスト](ipados.md)
- [マシンの作成と実行](../machines/create-and-run.md)
- [レガシーのファームウェアテスト結果（非推奨）](../legacy/firmware-results.md)
