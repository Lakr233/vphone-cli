# 概要

vphone-cli は Apple Silicon Mac で仮想 iPhone を実行します。このページでは、vphone-cli でできること、Mac に必要なもの、各プログラムの役割を説明します。

> [!WARNING]
> 本プロジェクトは、暗号資産やトークンを発行したことも、その発行を許可したこともありません。また、暗号資産による支払いや寄付は受け付けていません。本プロジェクトの名をかたって発行・宣伝されるものや、本プロジェクトとの関係をうたう暗号資産・トークンは、すべて詐欺です。

![macOS 上で動作する仮想 iPhone](../../demo.jpeg)

vphone-cli はセキュリティ研究、リバースエンジニアリング、デバッグ向けに Apple Silicon Mac 上で iOS と cloudOS を実行します。[`VPhoneHypervisor`](../../../VPhoneHypervisor/README.md)（`vphone-hv`）を使うと、Apple 公開の `Hypervisor.framework` 上で **Full SIP（`csrutil status: enabled`）**のまま動作します。従来の `Virtualization.framework` PV=3（`vphone-vm`）バックエンドも `VPhone.bundle` に残されています。

## 機能

- **グラフィカルウィンドウ：** Mac 上で仮想 iPhone の画面を操作し、アプリとファイルを閲覧し、スクリーンショットの撮影や画面収録ができます。
- **カスタムファームウェア：** システムにはあらかじめパッチが適用されており、[パッケージ環境](../machines/package-environment.md)をインストールできます。
- **バックアップと複製：** 仮想マシンの書き出し、読み込み、複製ができます。
- **自動化 API：** 任意で有効にできる、ローカルの HTTP と WebSocket のインターフェースです。[自動化 API](../machines/automation-api.md) をご覧ください。
- **追加の依存なし：** 実行時に Xcode、Python、Homebrew は不要です。

## 必要なもの

- macOS 15 以降を搭載した物理 Apple Silicon Mac。macOS の仮想マシン上では動作しません。
- 空きディスク容量。仮想マシンごとに標準で 64 GB の仮想ディスクを使い、ファームウェアにも別途容量が必要です。
- ネットワーク接続。システムの復元時に署名チケットをオンラインで取得します。
- **Full SIP にそのまま対応：** `VPhoneHypervisor` を使えば `csrutil status: enabled` のまま動作します（公開エンタイトルメント `com.apple.security.hypervisor` のみ。macOS 復旧や AMFI 許可リストは不要）。詳しくは[ホストの設定](host-setup.md)をご覧ください。旧 `Virtualization.framework` PV=3（`vphone-vm`）バックエンドの手順は[旧ホスト設定](legacy-sip-host-setup.md)にアーカイブされています。

## 5 つのプログラム

| プログラム | 役割 |
| --- | --- |
| `vphone-hv` | `com.apple.security.hypervisor` のみで動作するデフォルトの Full SIP `Hypervisor.framework` VMM（`VPhoneHypervisor`。`VPhone.bundle` 同梱かつ単体ビルド対応）。 |
| `vphone-launchpad` | `VPhone.bundle` のダウンロードとインストール、マシン管理を行う Mac アプリです。別途配布されます。 |
| `vphone-cli` | ファームウェアの準備、パッチの適用、システムの復元、仮想マシンの管理を行います。 |
| `vphone-vm` | 高度な研究向けのオプション `Virtualization.framework` PV=3 仮想マシンとウィンドウのプロセス（`--backend pv3`）。 |
| `vphoned` | 仮想マシン内の制御サービスです。ウィンドウの機能と API はこれを通じて動作します。 |

`vphone-cli`、`vphone-hv`、`vphone-vm`、`vphoned` は `VPhone.bundle` にまとめて同梱されています。Launchpad はこのバンドル内の `vphone-cli` を使って各仮想マシンを操作します。ターミナルから `vphone-cli` を直接実行することもできます。

## 関連項目

- [クイックスタート](quick-start.md)
- [ホストの設定](host-setup.md)
- [ダウンロード](downloads.md)
- [仮想マシンの作成と実行](../machines/create-and-run.md)
