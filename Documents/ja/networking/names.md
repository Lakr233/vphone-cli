# ネットワーク上の名前

このページでは 2 つの名前について説明します。ゲスト自身の `.local` 名と、ゲストが解決するこの Mac の `.local` 名です。

## ゲストの名前（mDNS）

標準ではオフです。ゲストがアナウンスする名前を設定します。

```sh
vphone-cli vm config <name> --mdns on
```

| 設定 | 効果 |
| --- | --- |
| `--mdns on` | ゲストが `<vm-name>.local` に応答します。仮想マシン名の英字と数字以外の文字はハイフンになります：`ipad_pro.13` は `ipad-pro-13.local` になります。 |
| `--mdns <name>` | ゲストが、選んだ別の名前に応答します。 |
| `--mdns off` | ゲスト本来の名前に戻ります。 |

ゲストは `vphone-hv` 内のユーザ空間ネットワークで名前をアナウンスします。同じサブネット上で実行中のほかの仮想マシンは（`--nat-peers off` を指定しない限り）mDNS で `<name>.local` を直接解決できますが、Mac 自身はこのネットワークに参加しないため、`<name>.local` は Mac 上では解決されません。Mac からゲストのサービスに到達するには、[ポート転送](port-forwarding.md)を使います。`iproxy` などの USB ツールは、マシン自身の usbmuxd を通じてゲストに到達します。[トンネルモード](tunnel.md#制限)をご覧ください。

`vm rename` は、`--mdns on` で仮想マシン名から作られた名前を変更します。手動で選んだ名前はそのまま残ります。

vphoned は、`vphone-hv` が接続するたびにゲストのネットワーク設定（`LocalHostName`）に名前を設定し、ゲストの mDNSResponder がゲストのネットワークでそれをアナウンスします。

## ゲスト内でのこの Mac の名前

標準ではオンです。`nat` と `tunnel` モードでは、ゲストはこの Mac の mDNS 名（`scutil --get LocalHostName` に `.local` を付けたもの）を、ゲートウェイ（標準は `192.168.127.1`）にすぐに解決します。ここへの接続は、QEMU や VirtualBox の `10.0.2.2` と同じように、Mac のループバック（`127.0.0.1`）に届きます。

これを無効にするには：

```sh
vphone-cli vm config <name> --mac-name off
```

ゲストのリゾルバが返す内容と、各アドレスに接続できるかどうかを確認するには：

```sh
vphone-launchpad-cli guest rpc <name> network.resolve '{"host":"<Mac>.local","family":"ipv4","port":8000}'
```

### 必要な理由

Mac はゲストのネットワークで自身の名前をアナウンスしないため、mDNS だけではゲストはその名前を解決できません。vphoned は、`/etc/hosts` の行と同じように、ゲスト自身の mDNSResponder にローカルレコードとして名前を登録します。どのネットワークにも何もアナウンスされず、`/etc/hosts` は編集されません。IPv6 の検索は引き続き mDNS に送られます。

## 関連項目

- [ネットワーク](overview.md)
- [MAC アドレスと IP アドレス](addresses.md)
- [トンネルモード](tunnel.md)
