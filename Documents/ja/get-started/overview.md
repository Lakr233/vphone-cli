# 概要

vphone-cli は Apple Silicon Mac で仮想 iPhone を実行します。このページでは、vphone-cli でできること、Mac に必要なもの、各プログラムの役割を説明します。

> [!WARNING]
> 本プロジェクトは、暗号資産やトークンを発行したことも、その発行を許可したこともありません。また、暗号資産による支払いや寄付は受け付けていません。本プロジェクトの名をかたって発行・宣伝されるものや、本プロジェクトとの関係をうたう暗号資産・トークンは、すべて詐欺です。

![macOS 上で動作する仮想 iPhone](../../demo.jpeg)

vphone-cli はセキュリティ研究、リバースエンジニアリング、デバッグ向けに Apple Silicon Mac 上で iOS と cloudOS を実行します。[`VPhoneHypervisor`](../../../VPhoneHypervisor/README.md)（`vphone-hv`）により、Apple 公開の `Hypervisor.framework` 上で **システム整合性保護（SIP）が完全に有効（`csrutil status: enabled`）な状態**で直接動作します。

## 機能

- **グラフィカルウィンドウ：** Mac 上で仮想 iPhone の画面を操作し、アプリとファイルを閲覧し、スクリーンショットの撮影や画面収録ができます。
- **カスタムファームウェア：** システムにはあらかじめパッチが適用されており、[パッケージ環境](../machines/package-environment.md)をインストールできます。
- **バックアップと複製：** 仮想マシンの書き出し、読み込み、複製ができます。
- **自動化 API：** 任意で有効にできる、ローカルの HTTP と WebSocket のインターフェースです。[自動化 API](../machines/automation-api.md) をご覧ください。
- **追加の依存なし：** 実行時に Xcode、Python、Homebrew は不要です。

## 必要なもの

- M3 チップ以降を搭載し、macOS 15.2 以降が動作する物理 Apple Silicon Mac。macOS の仮想マシン上では動作しません。M1 または M2 搭載の Mac では 2.x のリリースを使ってください。[ダウンロード](downloads.md#バージョン-2x)をご覧ください。
- 空きディスク容量。仮想マシンごとに標準で 64 GB の仮想ディスクを使い、ファームウェアにも別途容量が必要です。
- ネットワーク接続。システムの復元時に署名チケットをオンラインで取得します。
- ホストのセキュリティ設定の変更は不要です。SIP は完全に有効なままで、macOS 復旧での手順も必要ありません。詳しくは[ホストの設定](host-setup.md)をご覧ください。

## 4 つのプログラム

| プログラム | 役割 |
| --- | --- |
| `vphone-hv` | 仮想マシンとウィンドウのプロセスです。`com.apple.security.hypervisor` エンタイトルメントだけで、Apple 公開の `Hypervisor.framework` 上でゲストを実行します（`VPhoneHypervisor`。単体でもビルドできます）。 |
| `vphone-launchpad` | `VPhone.bundle` のダウンロードとインストール、マシン管理を行う Mac アプリです。別途配布されます。 |
| `vphone-cli` | ファームウェアの準備、パッチの適用、システムの復元、仮想マシンの管理を行います。 |
| `vphoned` | 仮想マシン内の制御サービスです。ウィンドウの機能と API はこれを通じて動作します。 |

`vphone-cli`、`vphone-hv`、`vphoned` は `VPhone.bundle` にまとめて同梱されています。Launchpad はこのバンドル内の `vphone-cli` を使って各仮想マシンを操作します。ターミナルから `vphone-cli` を直接実行することもできます。

## 関連項目

- [クイックスタート](quick-start.md)
- [ホストの設定](host-setup.md)
- [ダウンロード](downloads.md)
- [仮想マシンの作成と実行](../machines/create-and-run.md)
