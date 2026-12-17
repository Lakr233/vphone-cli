# ホストの設定

**完全なシステム整合性保護（Full SIP、`csrutil status: enabled`）**を有効にしたまま Apple Silicon Mac で `vphone` を実行できます。macOS 復旧での変更、`csrutil` フラグ、`nvram boot-args`、AMFI 許可リストは不要です。

macOS 15 以降を搭載した Apple Silicon Mac（M3 / M4 / M5 / M6 で検証済み）が必要です。

## 推奨：Full SIP 対応の `VPhoneHypervisor`（`vphone-hv`）

`VPhoneHypervisor` は、Apple 公開の `Hypervisor.framework` 上で未改変の Apple `vresearch1` / `vphone600`（`SPTM -> TXM -> XNU -> arm64e EL0`）スタックを直接実行します。必要なのは**公開エンタイトルメント `com.apple.security.hypervisor` のみ**です。

### 要件

- **Full SIP が有効**であること（`csrutil status` が `System Integrity Protection status: enabled.` を返すこと）。
- **Xcode Command Line Tools**（`xcode-select --install`）。フル版 Xcode、Python、Homebrew は不要です。

### ビルドとエンタイトルメントの確認

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

署名済みバイナリには以下のみが付与されます。

```xml
com.apple.security.hypervisor = true
```

### Full SIP 環境でのゲスト起動

ファームウェアファイル（`.im4p`、`.img4`、または展開済み `.raw` を自動判別）と `OpenSEP.bin` をディレクトリ（例：`./fw`）に配置し、次を実行します。

```sh
# デュアルコア CloudOS 起動（VirtIO-PCI + Metal ParavirtualizedGraphics + OpenSEP）
./vphone-hv --fw-dir ./fw --smp 2 --png frame.png --wd 16

# クアッドコア AP SMP（4 AP vCPU + OpenSEP = 5 同時 vCPU）
./vphone-hv --fw-dir ./fw --smp 4 --png frame.png --wd 14

# デュアルコア XNU と TZ0 上の正規 Apple SEPOS の同時実行
./vphone-hv --fw-dir ./fw --smp 2 --sepos-preboot --png frame.png --wd 16

# PCIe VirtIO-blk からの直接 APFS ルート起動（4 GiB DRAM、RAMDisk なし）
./vphone-hv --fw-dir ./fw --smp 2 --dram-mb 4096 --boot-disk \
  --disk /path/to/Disk.img --boot-manifest-hash <96桁16進UUID> --wd 30
```

アーキテクチャと Apple Silicon 各世代の検証マトリクスは [`VPhoneHypervisor` README](../../../VPhoneHypervisor/README.md) および [Full-SIP 検証レポート](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md) を参照してください。

## 旧バックエンド：`Virtualization.framework` PV=3（`vphone-vm`）

従来の `VPhone.bundle`（`vphone-vm`）および Launchpad の PV=3 バックエンドは Apple 非公開の `Virtualization.framework` エンタイトルメントに依存するため、macOS 復旧での SIP 緩和（`csrutil enable --without debug` と `csrutil allow-research-guests enable`）および `vphone-escalator` の許可リスト登録が必要です。

これらの手順は **[旧ホスト設定（SIP 緩和 / PV=3・アーカイブ）](legacy-sip-host-setup.md)** にアーカイブされています。

## 関連項目

- [旧ホスト設定（SIP 緩和 / PV=3・アーカイブ）](legacy-sip-host-setup.md)
- [クイックスタート](quick-start.md)
- [仮想マシンの作成と実行](../machines/create-and-run.md)
- [トラブルシューティング](../help/troubleshooting.md)
