# 网络

每台虚拟机有一种网络模式。本页介绍如何选择网络模式、在虚拟机运行时切换模式，以及如何为运行中的虚拟机断开网络；本节的其他页面介绍隧道模式、地址、端口转发和名称。

## 网络模式

| 模式 | 客户机如何访问互联网 | 适用情况 |
| --- | --- | --- |
| `nat` | 通过 `vphone-hv` 在 Mac 上建立的普通连接 | 默认模式。 |
| [`tunnel`](tunnel.md) | 方式相同，客户机的连接还可以经过 SOCKS5 代理 | Mac 上的工具需要观察或过滤客户机的连接。 |
| `bridged` | 直接接到主机网卡，并在该局域网获得自己的地址 | 局域网上的另一台电脑需要用客户机自己的地址访问它。 |
| `none` | 没有网络：网卡保留，链路断开 | 客户机必须保持离线。 |

在 `nat` 和 `tunnel` 模式下，客户机的网卡在 `vphone-hv` 内部实现，客户机的连接像其他 App 的连接一样遵循 Mac 的路由表，因此 Mac 上的 VPN 或代理 App 会承载它们。见[工作原理](tunnel.md#工作原理)。

在 `bridged` 模式下，Launchpad 的 helper 以 root 启动 `vphone-vmnet-relay`。中继把客户机接到主机网卡（未指定 `--bridge-interface` 时为当前网络服务的第一块网卡）。`vphone-hv` 仍然不提权。

虚拟机运行时，选择 **功能 → 网络 → 网络模式** 并选择一种模式。客户机保留其网络设备，无需重启即可切换到新网络，选择也会保存供下次启动使用。在 Launchpad 或通过 `vm config` 设置的模式在下次启动时生效。

在 `none` 模式下，客户机保留其网卡但链路断开。`none` 模式下不提供端口转发和 [主机链路](host-link.md)，切回 `nat` 或 `tunnel` 时会恢复。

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

## 虚拟机之间的互通

在 `nat` 和 `tunnel` 模式下，同一子网内运行中的虚拟机会通过 `vphone-hv` 内部的用户态二层交换机直接互通，包括 Bonjour（mDNS）和 IPv6 链路本地（`fe80::`）流量。虚拟 Apple Watch 与虚拟 iPhone 之间的配对即依赖该路径。未配置固定地址的虚拟机通过 DHCP 自动获得子网内互不冲突的地址（`192.168.127.3`、`.4`、`.5` 等），并在停止时自动释放。

如果希望某台虚拟机与其他虚拟机隔离，可以将其关闭：

```sh
vphone-cli vm config <name> --nat-peers off   # 与其他虚拟机隔离
vphone-cli vm config <name> --nat-peers on    # 默认开启
```

在 Launchpad 中，该开关位于虚拟机 Settings…（设置）的 Network（网络）部分，名称为**访问其他虚拟机**（Reach other machines），下次启动时生效。

## 为运行中的虚拟机断开网络

`vm network` 作用于运行中的虚拟机。`--mode` 的选择会保存供下次启动使用，链路和网络调节器的更改不会被保存：

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --mode tunnel # 切换网络模式，保存供下次启动使用
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

客户机会看到链路断开后又恢复。同样的请求也可以通过 `vphone.sock` 以 `{"t":"network"}` 发送，并附带 `"link":"down"` 或 `"link":"up"`；`"mode":"tunnel"` 会切换并保存模式。

> [!NOTE]
> `vm network --link` 和网络调节器选项只影响当前运行，不会更改网络模式。请使用 `vm network --mode` 或上面的菜单。`vm config` 设置的网络模式在下次启动时生效。

## 网络调节器

在运行中的 NAT 或隧道虚拟机上打开 **功能 → 网络 → 网络调节器…**。**功能 → 网络** 中还有 **蜂窝网络服务…** 和网络模式选项。设置会作用于该虚拟机双方向的以太网流量，包括 DNS 和 DHCP。Mac、其他虚拟机以及客户机控制套接字仍可访问。设置会在虚拟机停止前保持有效，切换网络模式时会跟随到新网络。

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

- [可选的客户机 SOCKS5 服务器](../../../Addons/SOCKS5/README.md)：通过 NAT 客户机建立 TCP 连接和收发 UDP 数据报
- [隧道模式](tunnel.md)：让客户机连接经过 SOCKS5 代理
- [MAC 与 IP 地址](addresses.md)：保存的 MAC 地址和固定地址
- [端口转发](port-forwarding.md)：把 Mac 上的端口转发到客户机
- [主机链路](host-link.md)：让 Mac 加入客户机的子网
- [网络上的名称](names.md)：客户机的 `.local` 名称，以及客户机中 Mac 的名称
