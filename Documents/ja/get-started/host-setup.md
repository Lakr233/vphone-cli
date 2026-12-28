# ホストの設定

Mac で vphone を実行できるかを確認します。ホストのセキュリティ設定は何も変更しません。システム整合性保護（SIP）は完全に有効なままで、macOS 復旧での手順、`csrutil`、boot-args はいずれも不要です。

## 要件

- Apple Silicon Mac。vphone は M1、M2、M3、M4、M5、M6 で検証しています。
- macOS 26 以降（テストおよびサポート対象。それより古い macOS バージョンでの不具合はサポート対象外です）。
- 物理 Mac。`vphone-hv` は macOS の仮想マシン内では動作しません。

## M1 搭載の Mac

M1 では vphone 3.3.0 以降が必要です。それより前の 3.x は M1 での起動を拒否します。

メモリは 16 GB を推奨します。8 GB の Mac ではマシンに 4 GB を割り当て（`--memory 4096`）、一度に 1 台だけ実行してください。負荷が高いときは iOS がアプリを終了することがあります。

## Mac を確認する

すべてのマシンは `vphone-hv` で動作します。`vphone-hv` は `VPhone.bundle/Contents/MacOS` に同梱され、公開エンタイトルメント `com.apple.security.hypervisor` だけを持ちます。この Mac で起動できるかを確認します。

```sh
vphone-cli host preflight
```

Mac の macOS が 15.2 より古い場合、Mac 自体が仮想マシンである場合、`vphone-hv` にエンタイトルメントがない場合、事前チェックは失敗し、サポート対象外の macOS 26 未満では警告を表示します。Launchpad も macOS 26 未満では起動のたびに警告ダイアログを表示します。

## 管理者パスワード

`vphone-cli` は `sudo` なしで、あなたのユーザ権限でマシンを作成、更新、実行します。管理者パスワードや Touch ID の確認を一切使わずに作業するには、`VPhone.bundle` をダウンロードし、`VPhone.bundle/Contents/MacOS/vphone-cli` を自分で実行してください（[仮想マシンの作成と実行](../machines/create-and-run.md)を参照）。

Launchpad は、特権ヘルパーのインストール時と特権操作の認可時に、管理者パスワードまたは Touch ID を求めます。理由は次のとおりです。

- Launchpad が起動したゲストは、Launchpad のマイク、カメラ、位置情報の許可を使います。そのため Launchpad は Core Bundle を root 所有のフォルダ `/Library/Application Support/vphone-launchpad/Bundles` に置き、あなたのユーザ権限で動くほかのプログラムがバンドルを差し替えてこれらの許可を借用できないようにしています。
- 代わりに Developer ID 署名を確認する方法では、公証済みの `VPhone.bundle` が必要です。このバンドルにはファームウェアやシステムコンポーネントにパッチを当てるコードが含まれ、ウイルス対策ソフトに誤検出されることがあるため、アドホック署名のままにしています。

## vphone-hv を単体でビルドする

`VPhoneHypervisor` は Xcode ワークスペースの外でもビルドできます。必要なのは Xcode Command Line Tools（`xcode-select --install`）だけです。

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

表示されるエンタイトルメントは次の 1 つだけです。

```xml
com.apple.security.hypervisor = true
```

配置したファームウェアで単体のバイナリを実行する方法は、[`VPhoneHypervisor` README](../../../VPhoneHypervisor/README.md) を参照してください。テストマトリクスは [Full-SIP 検証レポート](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md)にあります。

## 関連項目

- [クイックスタート](quick-start.md)
- [ダウンロード](downloads.md)
- [仮想マシンの作成と実行](../machines/create-and-run.md)
- [トラブルシューティング](../help/troubleshooting.md)
