# ホストの設定

Mac で vphone を実行できるかを確認します。3.0 以降、vphone は Apple 公開の `Hypervisor.framework` を使う `vphone-hv` でゲストを実行するため、システム整合性保護（SIP）は完全に有効なままです。

## 要件

- M3 チップ以降を搭載した Apple Silicon Mac。vphone は M3、M4、M5、M6 で検証しています。M1 と M2 はテストしていません。
- macOS 15.2 以降。
- 物理 Mac。`vphone-hv` は macOS の仮想マシン内では動作しません。

ホストのセキュリティ設定は何も変更しません。macOS 復旧、`csrutil`、boot-args、AMFI 許可リストはいずれも不要です。Research Guests は無効のままでかまいません。

## デフォルトのバックエンド

`vphone-hv` は `VPhone.bundle/Contents/MacOS` に同梱され、公開エンタイトルメント `com.apple.security.hypervisor` だけを持ちます。次の操作では、これがデフォルトのバックエンド（`--backend hypervisor`）です。

- `vphone-cli vm create` と `vphone-cli vm launch`
- DFU 復元：`vphone-cli vm launch --dfu` の後に `vphone-cli restore`
- テンプレートの作成
- Launchpad の **New Machine**

この Mac で起動できるかを確認します。

```sh
vphone-cli host preflight
```

Mac 自体が仮想マシンである場合や、`vphone-hv` にエンタイトルメントがない場合、事前チェックは失敗します。

## 管理者パスワード

IPSW からマシンを作成するときは、`cfw install` がゲストのディスクを root でマウントするため、管理者パスワードを一度求められます。Launchpad はこれをヘルパーで行います。既存のテンプレートからマシンを複製する場合、root は不要です。どちらの手順も SIP には関係しません。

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

## PV=3 バックエンド

PV=3 バックエンドの `vphone-vm` は、Apple 非公開の `Virtualization.framework` エンタイトルメントを使います。macOS 復旧での SIP の緩和、Research Guests の有効化、`vphone-escalator` の許可リストが必要なのは、このバックエンドだけです。1 台のマシンでこのバックエンドを使うには、次のようにします。

```sh
vphone-cli vm config myphone --backend pv3        # use vphone-vm
vphone-cli vm config myphone --backend hypervisor # back to vphone-hv
```

先に[旧ホスト設定（SIP 緩和 / PV=3・アーカイブ）](legacy-sip-host-setup.md)の説明に従ってホストを設定してください。

## 関連項目

- [旧ホスト設定（SIP 緩和 / PV=3・アーカイブ）](legacy-sip-host-setup.md)
- [クイックスタート](quick-start.md)
- [仮想マシンの作成と実行](../machines/create-and-run.md)
- [トラブルシューティング](../help/troubleshooting.md)
