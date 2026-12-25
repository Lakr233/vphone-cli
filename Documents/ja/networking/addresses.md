# MAC アドレスと IP アドレス

このページでは、ゲストの保存された MAC アドレスと、ゲストへの固定 IPv4 アドレスの割り当てについて説明します。

## MAC アドレス

最初の起動時に、ゲストのネットワークカードにはランダムなローカル管理の MAC アドレスが割り当てられ、マシン識別子と同じように `config.plist` に保存されます。これにより、ゲストは起動をまたいで 1 つのアイデンティティと 1 つの DHCP リースを保ちます。

設定または置き換えるには：

```sh
vphone-cli vm config <name> --mac 02:11:22:33:44:55
vphone-cli vm config <name> --mac random   # a new one now
vphone-cli vm config <name> --mac auto     # a new one at the next launch
```

複製したマシンは、マシン識別子と同じく元のマシンの MAC を引き継ぎます。両方を同時に実行する前に、コピーに新しいアイデンティティと MAC を与える `vm clone --new-identity` で複製するか、コピーに新しい MAC を設定してください。`--new-identity` は、コピーの固定アドレス、ポート転送、[ホストリンク](host-link.md)、mDNS 名も消去します。

## 固定アドレス

`--ip` でゲストに固定の IPv4 アドレスを割り当てます。プレフィックスを省くと `/24` とみなされます。`--gateway` と `--dns` は省略できます。`auto` を指定すると標準に戻ります。`--ip dhcp` で固定アドレスを削除します。

```sh
vphone-cli vm config <name> --ip 192.168.70.10
vphone-cli vm config <name> --network tunnel --ip 10.20.0.5/16 --dns 1.1.1.1
vphone-cli vm config <name> --ip dhcp
```

`nat` と `tunnel` モードでは、アドレスは任意のプライベートサブネット（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`）上に置けます。ネットワーク自身の DHCP が割り当てます。ゲートウェイは DNS リゾルバも兼ね、`--gateway` で別のアドレスを指定しない限り、サブネットの最初のアドレスです。固定アドレスがない場合、ゲストには `192.168.127.3/24` が割り当てられます。[ゲストから見える内容](tunnel.md#ゲストから見える内容)をご覧ください。

## 関連項目

- [ネットワーク](overview.md)
- [ポート転送](port-forwarding.md)
- [トンネルモード](tunnel.md)
