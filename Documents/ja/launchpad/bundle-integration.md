# VPhone バンドルの組み込み

このページは、`vphone-launchpad` のように `VPhone.bundle` を同梱したり操作したりするアプリケーションを作る人向けです。バンドルの中身と、組み込む側のアプリケーションが担う責任について説明します。

## ビルドと検証

```sh
xcodebuild -workspace VPhone.xcworkspace -scheme VPhone \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/XcodeBundle build
```

`VPhone` スキームが `VPhone.bundle` を生成し、ビルドの一部として `ValidateBundle.sh` がそれをチェックします。

## 組み込み方

- バンドルはそのままの形で保ち、`Contents/MacOS/vphone-cli` をプロセスとして起動します。バンドルは実行ファイルとリソースのコンテナであり、macOS のアプリでも動的に読み込むプラグインでもありません。CLI は、自身の実行ファイルのパスを解決して、対になる `vphone-hv` を見つけます。
- バンドル全体を、バージョン付きの 1 つの単位としてインストールし更新します。署名済みのバイナリをその場で書き換えないでください。
- ダウンロード、リリースの検証、ホストでの実行許可、インストールと更新のポリシーは、組み込む側のアプリケーションが担います。デベロッパツールへのアクセスは、別のホスト側の判断です。
- 仮想マシンのライブラリとキャッシュは `VPhone.bundle` の外、標準では `~/.vphone` に置かれます。ホスト側の仮想マシンの出力はモード `0777` を使うため、root で実行した作成処理の後でも、別のワークステーションプロセスからアクセスできます。`Disk.img` 内のゲストのファイルシステムのアクセス権は、独自の意味を保ちます。

## バンドルの中身

| パス | 役割 |
| --- | --- |
| `Contents/MacOS/vphone-cli` | エンタイトルメントを持たないコマンドのエントリポイント |
| `Contents/MacOS/vphone-hv` | `Hypervisor.framework` 上の仮想マシンとウィンドウのプロセス。公開エンタイトルメント `com.apple.security.hypervisor` のみを持ちます |
| `Contents/MacOS/libswiftCompatibilitySpan.vphone.dylib` | macOS 15 上の `vphone-hv` 用の Swift バックデプロイライブラリ |
| `Contents/MacOS/libvphone-kmutil-shim.dylib` | root なしで kernelcache ミックスをリンクする、アドホック署名された `kmutil` に挿入されます |
| `Contents/Frameworks/VPhonePatchKit.framework` | `vphone-cli` とインポートされたパッチセットがリンクするパッチ API |
| `Contents/Helpers/VPhoneLocation.app` | macOS に Mac の位置情報を求め、ゲストに渡します |
| `Contents/Resources/OpenAVB/OpenAVB.bin`、`Contents/Resources/OpenSEP/OpenSEP.bin` | すべてのマシンが起動に使うブート ROM と SEP ROM |
| `Contents/Resources/guest-resources/vphoned` | 独自のエンタイトルメントを持つ署名済みのゲストデーモン。隣に `vphoned-tvos`、`vphoned-watchos`、`vphoned-visionos` があります。バンドルに未署名のコピーは含まれません |
| `Contents/Resources/guest-resources/*.dylib` | ゲストライブラリ：launchd フック、SystemHook、カメラフック、GPU コンパイラプラグイン、[`VPhoneGuestComponents`](../../../VPhoneGuestComponents/README.md) に記載された修正とデバイスアダプタ |
| `Contents/Resources/guest-resources/*.plist` | ゲストの launch daemon の構成、カメラフックと MISFix のフィルタ |
| `Contents/Resources` | ローカライズされた文字列とライセンス。署名スクリプトやエンタイトルメントファイルは同梱されません |

`Contents/MacOS` には Mac 上で動作するプログラムだけが入ります。`guest-resources` にはゲストにインストールされるファイルだけが入り、その中の Mach-O はすべて iOS 向けにビルドされています。`ValidateBundle.sh` がこの 2 つの規則を強制します。

## 署名

実行可能なペイロードはすべてアドホックのコード署名を使っており、意図的に Apple の公証へ提出していません。`VPhone.bundle` にはファームウェアやゲストのシステムコンポーネントを書き換えるコードが含まれており、公証のためにアップロードするとウイルス対策ソフトに誤検出されやすいためです。`vphone-hv` は公開エンタイトルメント `com.apple.security.hypervisor` を、`vphoned` はゲスト用の独自のエンタイトルメントを持ちます。非公開のエンタイトルメントを持つホストのプログラムはありません。バンドルには `CFBundleExecutable`、アプリランチャー、SMJobBless ヘルパー、インストーラ、パスワード入力、自動的な root 権限の取得のいずれもありません。

`VPhone.bundle` がアドホック署名のままであるため、`vphone-launchpad` は `SMJobBless` ヘルパーと root 所有のバンドルストアを維持し、`vphone-launchpad-launcher` が Launchpad のプライバシー許可を共有する前にバンドルのパスを信頼できるようにしています。ヘルパーや管理者確認を一切使わない完全な `sudo` レス構成が必要な場合は、Launchpad を介さずに `VPhone.bundle/Contents/MacOS/vphone-cli` を直接手動で呼び出してください。

## プライバシーの許可

macOS は、責任プロセスに代わってプライバシーの許可（マイク、位置情報）を求め、その許可をプロセスのコード署名に紐付けます。

- 責任を放棄した状態で `vphone-cli` を起動すると、`vphone-cli` が `vphone-hv` の責任プロセスになります。`vphone-cli` はアドホック署名なので、バンドルを新しくビルドするたびに再び許可を求められます。
- 署名が変わらないプロセスの通常の子プロセスとして、責任を放棄せずに `vphone-cli` を起動すると、許可を求められるのは一度だけです。

Launchpad は、自身の `Contents/MacOS` に含まれる `vphone-launchpad-launcher` を使って後者の方法を取っています。macOS はそこにあるツールを、それを含むアプリに帰属させるため、許可の確認、利用目的の説明、許可はそのアプリのものになります。Hardened Runtime では、アプリのメイン実行ファイルが対応するリソースエンタイトルメント（`com.apple.security.device.audio-input`、`com.apple.security.personal-information.location`）を持っている必要があります。持っていない場合、macOS は確認せずに要求を拒否します。

## バージョンの互換性

Launchpad は、自身と同じシリーズ（バージョンの最初の 2 つの数字）のバンドルだけを受け入れます。`VPhoneLaunchpadNames.isCompatibleBundleVersion`（[`VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift`](../../../VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift) 内）が、バンドルのバージョンを Launchpad 自身のバージョンと比較します。これとは別の最小バージョンはありません。Launchpad 3.0.y はどのバンドル 3.0.x も受け入れ、2.x と 3.1 以降を拒否します。同じシリーズ内のパッチリリースは、どちらの方向にも互換性を保ちます。Launchpad がバンドルに依存している部分（`vphone-cli` の引数や出力、バンドルのレイアウトやレシート）を変更するには新しいマイナーバージョンが必要で、それが新しいシリーズの始まりになります。

## 関連項目

- [Core Bundle とローカルビルド](core-bundles.md)
- [Launchpad コマンドライン](launchpad-cli.md)
- [ホストの設定](../get-started/host-setup.md)
