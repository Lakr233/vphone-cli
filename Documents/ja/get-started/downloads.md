# ダウンロード

ダウンロードする Launchpad のバージョンと、それに対応する `VPhone.bundle` を選びます。最新のリリースに公証済みの Launchpad がない場合や、バージョンを手動で合わせる必要がある場合にこのページを使います。

## 各リリースの内容

各[リリース](https://github.com/Lakr233/vphone-cli/releases)には最大 4 つのファイルがあります。

| ファイル | 内容 |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Apple による署名と公証を受けた Launchpad です。ある場合はこちらをダウンロードしてください。 |
| `vphone-launchpad-<version>.zip` | 公証されていない Launchpad です。初めて開くときに macOS にブロックされます。 |
| `VPhone-<version>.zip` | `VPhone.bundle`（アドホック署名、未公証）。Launchpad が自動でダウンロードしてインストールします。自分でダウンロードするのは、[Launchpad なしで `vphone-cli` を使う](host-setup.md#管理者パスワード)場合だけです。 |
| `vphone-skills-<version>.zip` | `vphone-guest-control` エージェントスキルです。Claude Code や Codex などのコーディングエージェントが vphone を操作できるようにします。 |

公証されていないバージョンを開くには、一度開いてから **システム設定 > プライバシーとセキュリティ** に移動し、**このまま開く** をクリックします。

## 公証済みの Launchpad バージョン

| シリーズ | 公証済み | 未公証 |
| --- | --- | --- |
| 3.6 | 3.6.0 | — |
| 3.5 | 3.5.1 | 3.5.0 |
| 3.4 | 3.4.0, 3.4.3, 3.4.6, 3.4.7 | 3.4.1, 3.4.2, 3.4.4, 3.4.5 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |

1.x と 2.x は非推奨です。[レガシーバージョン](../legacy/versions.md)をご覧ください。

## Launchpad と VPhone.bundle の対応

Launchpad と同じシリーズの `VPhone.bundle` を使います。シリーズとはバージョンの最初の 2 つの数字のことです。Launchpad 3.5.0 はどの `VPhone.bundle` 3.5.x とも動作し、それ以外のシリーズは古いものも新しいものもすべて拒否します。

同じシリーズの中では、最新の `VPhone.bundle` をインストールしてください。パッチリリースは、Launchpad とバンドルの連携方法を変えずに問題を修正するものです。

### Launchpad をアップデートする

3.4.3 以降、公証済みの Launchpad は自身をアップデートできます。アプリメニューで**アップデートを確認…**を選び、**アップデートして再起動**をクリックしてください。Launchpad が確認するのはこの項目を選んだときだけで、自動では確認しません。新しいバージョンは、公証済みで、お使いのアプリと同じ Developer ID で署名されている場合にだけインストールされます。

3.4.2 以前のバージョン、または公証されていない Launchpad をお使いの場合は、リリースページから新しいバージョンをダウンロードし、手動で古いアプリと置き換えてください。

### マシンを新しいシリーズに移す

Launchpad を新しいシリーズのものに置き換えても、マシンとそのデータは残っています。ただし、どのマシンも古いシリーズの `VPhone.bundle` に紐付いているため、Launchpad はそのままでは起動しません。

1. **Core Bundle**（コアバンドル）で新しい `VPhone.bundle` をインストールします。
2. **Machines**（マシン）で停止中のマシンを 1 台以上選び、メニューの **Maintenance**（メンテナンス）から **Change Core Bundle…**（コアバンドルを変更…）を選びます。
3. 新しいバージョンを選び、**Update guest environment**（ゲスト環境を更新）をオンのままにして、**Apply**（適用）をクリックします。ゲスト内部の修正は、この更新で初めて反映されます。

コマンドラインでは、停止中のマシンごとに `vphone-launchpad-cli vm set-bundle <name> <version> --update-environment` を実行します。

3.4 では、3.3 以前で保存したゲストの状態を読み込めません。マシンを通常どおり起動してください。

## 最近のシリーズで追加されたもの

| シリーズ | 追加 |
| --- | --- |
| 3.7 | `bridged` ネットワークを戻します。ゲストは Launchpad の helper が起動する root の `vphone-vmnet-relay` を通じてホストの LAN に入ります。`vphone-hv` は権限を上げません。 |
| 3.5 | 同じサブネット上の実行中マシン同士が直接通信できるようになります（Bonjour と IPv6 リンクローカルを含み、仮想 Apple Watch と仮想 iPhone のペアリングに対応）。重複しない DHCP リースの自動割り当てと、`--nat-peers off` / **ほかのマシンにアクセス**による隔離スイッチを追加します。 |
| 3.4 | `VPhone.bundle` を更新すると、マシンの[テンプレート](../storage/templates.md)をその場でアップグレードします。ダウンロードも復元も不要です。保存したゲストの状態を、複数の CPU コアで同時に読み込みます。 |
| 3.3 | M1 を含むすべての Apple Silicon Mac で動作します。[実行中のマシンを USB で Mac に接続](../launchpad/usb-connection.md)して Xcode と Finder で使えます。[ディスクが別のコンピュータにある](../storage/remote-disks.md)マシンを動かせます。Mac のキーボードが再び使え、iOS 27.3 の画面がウィンドウに表示されます。 |
| 3.2 | M2 で動作します。ウォームスナップショット、ネットワーク回線調整、セルラー、気圧計、WebGPU のサポートを追加します。 |
| 3.1 | `vphone-cli` が `sudo` なしで、あなたのユーザ権限でマシンを作成、更新します。 |
| 3.0 | SIP を完全に有効にしたまま、すべてのマシンを `vphone-hv` で実行します。M3 以降の Mac が必要です。 |

## 関連項目

- [クイックスタート](quick-start.md)
- [Core Bundle](../launchpad/core-bundles.md)
- [Launchpad コマンドライン](../launchpad/launchpad-cli.md)
