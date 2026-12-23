# 网络

每台虚拟机有一种网络模式。本页介绍如何选择网络模式，以及如何为运行中的虚拟机断开网络；本节的其他页面介绍隧道模式、地址、端口转发和名称。

## 网络模式

| 模式 | 客户机如何访问互联网 | 适用情况 |
| --- | --- | --- |
| `nat` | 通过 `vphone-hv` 在 Mac 上建立的普通连接 | 默认模式。 |
| [`tunnel`](tunnel.md) | 方式相同，客户机的连接还可以经过 SOCKS5 代理 | Mac 上的工具需要观察或过滤客户机的连接。 |
| `none` | 没有网络设备 | 客户机必须保持离线。 |

在 `nat` 和 `tunnel` 模式下，客户机的网卡在 `vphone-hv` 内部实现，客户机的连接像其他 App 的连接一样遵循 Mac 的路由表，因此 Mac 上的 VPN 或代理 App 会承载它们。见[工作原理](tunnel.md#工作原理)。

网络模式保存在虚拟机的 `config.plist` 中，在虚拟机启动时读取，因此更改会在下次启动时生效。在 2.x 中设为 `bridged` 的虚拟机会以 `nat` 启动，它的固定地址会被丢弃，因为那是局域网中的地址；如有需要，请用 `vm config --ip` 重新设置一个。

## 选择模式

在 Launchpad 中：

1. 停止虚拟机。
2. 在 `⋯` 菜单或右键菜单中选择 Settings…（设置）。
3. 在 Network（网络）部分选择模式。

New Machine（新建虚拟机）在 Advanced Options（高级选项）中设置模式。选中一台虚拟机时，Settings… 中还有 Address（地址）和 Port Forwarding（端口转发）部分。

在命令行中：

```sh
vphone-cli vm config <name> --network tunnel
# or through Launchpad
vphone-launchpad-cli exec vm config <name> --network tunnel
```

## 为运行中的虚拟机断开网络

`vm network` 作用于运行中的虚拟机，它所做的一切都不会被保存：

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

客户机会看到链路断开后又恢复。同样的请求也可以通过 `vphone.sock` 以 `{"t":"network"}` 发送，并附带 `"link":"down"` 或 `"link":"up"`。

> [!NOTE]
> 运行中的虚拟机无法切换到其他网络：`vm network` 只会把网线重新接回虚拟机启动时所用的网络。要更改模式，请使用 `vm config` 并重新启动虚拟机。

## 网络调节器

在运行中的 NAT 或隧道虚拟机上打开 **功能 → 网络调节器…**。设置会作用于该虚拟机双方向的以太网流量，包括 DNS 和 DHCP。Mac、其他虚拟机以及客户机控制套接字仍可访问。设置会在虚拟机停止前保持有效。

```sh
vphone-cli vm network Clementine --profile poor-wifi
vphone-cli vm network Clementine --download 5 --upload 1 --latency 100 --jitter 20
vphone-cli vm network Clementine --inbound-loss 2 --outbound-loss 1
vphone-cli vm network Clementine --json
vphone-cli vm network Clementine --offline
vphone-cli vm network Clementine --online
vphone-cli vm network Clementine --disable-conditioner
vphone-cli vm network Clementine --enable-conditioner
vphone-cli vm network Clementine --reset-conditioner
```

选择配置档会替换所有限制并退出离线模式。单独的选项会覆盖该配置档或更新当前限制。速率单位为 Mbps（0 表示不限速）。延迟为单向毫秒值。使用 `--inbound-latency` 或 `--outbound-latency` 可覆盖 `--latency`，使用 `--loss` 可同时设置双方向相同的丢包率。查看 `vm network --help` 以获取配置档 ID。

`--offline` 会在保持链路连接的情况下丢弃所有数据帧；如需拔掉网卡，请单独使用 `--link down`。停用调节器会保留当前数值，重置则会清空它们。修改设置时，已在队列中的数据帧会保留各自的投递时间；断开链路或停用调节器则会清空队列。

通过 Launchpad 使用时，可运行 `vphone-launchpad-cli exec --bundle <version> vm network Clementine --profile edge`。自动化客户端可通过 `vphone.sock` 发送 `{"t":"network.conditioner","settings":{"profile":"edge","enabled":true,"offline":false}}`；省略 `settings` 可读取当前值。

## 另请参阅

- [隧道模式](tunnel.md)：让客户机连接经过 SOCKS5 代理
- [MAC 与 IP 地址](addresses.md)：保存的 MAC 地址和固定地址
- [端口转发](port-forwarding.md)：把 Mac 上的端口转发到客户机
- [网络上的名称](names.md)：客户机的 `.local` 名称，以及客户机中 Mac 的名称
