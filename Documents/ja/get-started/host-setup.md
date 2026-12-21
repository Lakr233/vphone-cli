# ホストの設定

Mac で vphone を実行できるかを確認します。vphone は Apple 公開の `Hypervisor.framework` を使う `vphone-hv` でゲストを実行するため、システム整合性保護（SIP）は完全に有効なままです。

## 要件

- M2 チップ以降を搭載した Apple Silicon Mac。vphone は M2、M3、M4、M5、M6 で検証しています。
- macOS 15.2 以降。
- 物理 Mac。`vphone-hv` は macOS の仮想マシン内では動作しません。

ホストのセキュリティ設定は何も変更しません。macOS 復旧、`csrutil`、boot-args はいずれも不要です。

## M1 搭載の Mac

vphone 3.x は M1 では起動しません。M1 ではまだテストされていません。これらの Mac では 2.x のリリースを引き続き使ってください。2.x のリリースは引き続きダウンロードできます。[ダウンロード](downloads.md#バージョン-2x)をご覧ください。2.x では SIP の緩和が必要です。手順は [2.21 のマニュアルのホストの設定](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/ja/get-started/host-setup.md)にあります。

## Mac を確認する

`vphone-hv` は `VPhone.bundle/Contents/MacOS` に同梱され、公開エンタイトルメント `com.apple.security.hypervisor` だけを持ちます。すべてのマシンはこれで動作します。`vm create`、`vm launch`、DFU 復元、テンプレートの作成、Launchpad の **New Machine** も同じです。

この Mac で起動できるかを確認します。

```sh
vphone-cli host preflight
```

Mac が M1 搭載の場合、Mac の macOS が 15.2 より古い場合、Mac 自体が仮想マシンである場合、`vphone-hv` にエンタイトルメントがない場合、事前チェックは失敗します。

## 管理者パスワード

`vphone-cli` は `sudo` なしで、あなたのユーザ権限でマシンを作成、更新、実行します。管理者パスワードや Touch ID の確認を一切使わない完全な `sudo` レスの運用が必要な場合は、`VPhone.bundle` を直接ダウンロードして `VPhone.bundle/Contents/MacOS/vphone-cli` を手動で呼び出してください（[仮想マシンの作成と実行](../machines/create-and-run.md)を参照）。

Launchpad は意図的に `SMJobBless` 特権ヘルパーを残しており、ヘルパーのインストール時および特権操作の認可時に管理者パスワードまたは Touch ID を求めます。`vphone-launchpad-launcher` はゲストが Launchpad のマイク、カメラ、位置情報の許可を共有できるようにするため、ローカルの非特権プロセスがバンドル内のバイナリを差し替えてそれらの権限を借用するのを防ぐ目的で、Launchpad は Core Bundle を root 所有のディレクトリ（`/Library/Application Support/vphone-launchpad/Bundles`）に配置しています。この root 所有ストアを Developer ID 署名の検証に置き換えるには `VPhone.bundle` を Apple の公証へ提出する必要がありますが、`VPhone.bundle` にはファームウェアやシステムコンポーネントを書き換えるコードが含まれており、ウイルス対策ソフトによる誤検出を招きやすいため公証には適していません。そのため `VPhone.bundle` はアドホック署名のまま維持し、Launchpad も現在のヘルパー構成を保ちます。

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
