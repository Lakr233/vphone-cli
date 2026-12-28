# MAC 与 IP 地址

本页介绍客户机保存的 MAC 地址，以及如何为客户机设置固定 IPv4 地址。

## MAC 地址

首次启动时，客户机的网卡会获得一个随机的本地管理 MAC 地址，并像机器标识符一样保存在 `config.plist` 中。这样客户机在多次启动之间始终保持同一个身份和同一个 DHCP 租约。

设置或更换 MAC 地址：

```sh
vphone-cli vm config <name> --mac 02:11:22:33:44:55
vphone-cli vm config <name> --mac random   # a new one now
vphone-cli vm config <name> --mac auto     # a new one at the next launch
```

克隆的虚拟机会像保留机器标识符一样保留原虚拟机的 MAC 地址。要同时运行两者，请用 `vm clone --new-identity` 克隆（这会给副本新的身份和 MAC 地址），或者为副本设置新的 MAC 地址。`--new-identity` 还会清除副本的固定地址、端口转发、[主机链路](host-link.md)和 mDNS 名称。

## 固定地址

`--ip` 为客户机设置固定 IPv4 地址。不带前缀长度时默认为 `/24`。`--gateway` 和 `--dns` 是可选的；设为 `auto` 会恢复默认值。`--ip dhcp` 删除固定地址。

```sh
vphone-cli vm config <name> --ip 192.168.70.10
vphone-cli vm config <name> --network tunnel --ip 10.20.0.5/16 --dns 1.1.1.1
vphone-cli vm config <name> --ip dhcp
```

在 `nat` 和 `tunnel` 模式下，地址可以位于任意私有子网（`10.0.0.0/8`、`172.16.0.0/12` 或 `192.168.0.0/16`）。该地址由网络自己的 DHCP 分配。网关同时也是 DNS 解析器，默认为子网的第一个地址，除非 `--gateway` 指定了其他地址。没有固定地址时，`192.168.127.0/24` 上第一台运行的虚拟机获得 `192.168.127.3/24`，同时运行的其他虚拟机依次获得下一个空闲地址（`192.168.127.4/24`、`192.168.127.5/24` 等），并在各自停止时自动释放；见[客户机看到的网络](tunnel.md#客户机看到的网络)。

## 另请参阅

- [网络](overview.md)
- [端口转发](port-forwarding.md)
- [隧道模式](tunnel.md)
