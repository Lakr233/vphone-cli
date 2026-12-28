# 隧道模式

要让客户机的连接经过 SOCKS5 代理，以便 Mac 上的工具观察或过滤它们，请使用 `tunnel` 模式。除此之外，它与 `nat` 的工作方式相同：关于客户机看到的网络、限制和工作原理的几节对两者都适用。

## 开启

停止虚拟机，然后运行：

```sh
vphone-cli vm config <name> --network tunnel
```

在 Launchpad 中，在虚拟机 Settings…（设置）的 Network（网络）部分选择 `tunnel`。

## 检查是否生效

1. 启动虚拟机，等待它完成启动。
2. 读取客户机的地址：

   ```sh
   vphone-launchpad-cli guest rpc <name> device.network
   ```

   `en0` 应显示 `192.168.127.3`（子网上已有其他运行中虚拟机时，则为 `vphone-cli vm network <name> --json` 中的 `leased_ipv4`，例如 `192.168.127.4`）。如果只显示 `fe80::` 地址，说明 DHCP 尚未完成。请等几秒钟再试。
3. 在客户机中打开一个网页：

   ```sh
   vphone-launchpad-cli guest rpc <name> apps.open_url '{"url":"https://example.com"}'
   ```

4. 在 Mac 上确认这些连接属于 `vphone-hv`，并且使用的是 VPN 的地址：

   ```sh
   lsof -nP -a -i -p "$(pgrep -f 'vphone-hv.*<name>')"
   ```

## 客户机看到的网络

| 项目 | 值 |
| --- | --- |
| 客户机地址 | 由 DHCP 分配的 `192.168.127.3/24`（同时运行多台虚拟机时为 `192.168.127.0/24` 上的下一个空闲地址），或[固定地址](addresses.md#固定地址) |
| 网关和 DNS | `192.168.127.1`，或固定地址所在子网的第一个地址 |
| MTU | 1500 |
| DNS | 发往 `192.168.127.1` 的查询会交给 Mac 的解析器 |
| 发往网关的其他连接 | Mac 的回环地址 `127.0.0.1`（TCP 和 UDP） |

在代理 App 中，客户机会显示为一个独立的客户端，以虚拟机的名称命名，App 的规则会像对其他 App 一样应用于它。

## 让客户机 TCP 经过 SOCKS5 代理

先停止虚拟机，然后执行：

```sh
vphone-cli vm config <name> --intercept socks5://host:1080
```

该设置仅在 `tunnel` 模式下生效。虚拟机运行时切换到 `tunnel` 模式会使用当前设置，切离 `tunnel` 模式会清除已保存的拦截设置；否则在下次启动时生效。客户机的每个 TCP 连接都会通过代理打开，并用 SOCKS5 CONNECT 连到其原始目的地。发往网关的流量仍然直接连接到 Mac 的回环地址（`127.0.0.1`），不经过代理。发往同一子网上其他运行中虚拟机的直接二层流量也会留在本地对等交换机内，不经过 `--intercept`（以及 `--intercept-udp`）；如需关闭该路径以严格隔离，请加上 `--nat-peers off`。

QUIC 运行在代理不承载的 UDP 之上，因此 QUIC App 会绕过代理。加上 `--intercept-block-quic` 可丢弃客户机发往 443 端口的 UDP，促使这些 App 回退到代理可以承载的 TCP：

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-block-quic
```

`vphone-cli vm info <name>` 会显示当前生效的代理以及是否开启了 QUIC 拦截。密码在这里以及 `vm info --json` 和 `vm list --json` 中都会被隐去。`--no-intercept` 会移除代理，但 QUIC 拦截仍保持开启；用 `--no-intercept-block-quic` 关闭它。

### UDP 与 DNS

默认情况下客户机的 UDP 不经过代理。加上 `--intercept-udp`，即可通过 SOCKS5 UDP ASSOCIATE 让 UDP 经代理发送；代理必须支持该命令。此时客户机的 DNS 仍使用 Mac 的解析器，除非再指定 `--intercept-dns <ipv4>`，这会把 DNS 经代理发往该解析器：

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-udp --intercept-dns 1.1.1.1
```

这两个选项都要求在 `tunnel` 模式下同时设置 `--intercept`。客户机的每个 UDP 流都会占用一个代理关联。拦截采用失败即关闭：如果代理拒绝或无法连接该关联，数据报会被丢弃，绝不会通过直连套接字发送。启用后，`vphone-cli vm info <name>` 会显示 `udp` 和 `dns <ip>`。用 `--no-intercept-udp` 和 `--no-intercept-dns` 关闭；`--no-intercept` 也会同时清除这两项。

### 凭据

需要用户名和密码的代理会从 URL 中获取它们。不要把明文密码直接写在命令行上：它对 `ps` 可见、会留在 shell 历史中，并会以明文存入磁盘上的虚拟机清单。请改用由 `vphone-cli` 在每次启动虚拟机时解析的 `${env:NAME}` 占位符，从环境变量中读取。单引号可阻止 shell 展开它：

```sh
vphone-cli vm config <name> --intercept 'socks5://user:${env:PROXY_PASS}@host:1080'
```

变量是从启动虚拟机的进程的环境中读取的，因此请把它设在 `vm launch` 上，而不是 `vm config` 上。请从钥匙串取值，不要直接输入密码，否则它会留在 shell 历史中：

```sh
PROXY_PASS="$(security find-generic-password -s <item> -w)" vphone-cli vm launch <name>
```

从 Launchpad 启动的虚拟机会继承 Launchpad 的环境，其中没有该变量。此时占位符未定义，拦截会失败关闭（fail closed），客户机 TCP 会被重置，直到你从带有该变量的进程重新启动虚拟机。

## 限制

- **访问互联网仅支持 IPv4。** 客户机不会获得 IPv6 互联网出口；但除非设置了 `--nat-peers off`，否则 IPv6 链路本地（`fe80::`）和多播帧（包括 mDNS `ff02::fb`）仍可在同一子网的运行中虚拟机之间直接传递。
- **除转发端口和主机链路外，无法从 Mac 或局域网入站连接。** Mac 或局域网上的任何设备都无法通过这个网络访问客户机，[端口转发](port-forwarding.md)中列出的端口和[主机链路](host-link.md)除外；同一子网内其他运行中的虚拟机则可直接互通（除非设置了 `--nat-peers off`）。USB 访问（`iproxy`、`ideviceinstaller`）和 `vphone.sock` 不使用客户机网络，因此仍可正常使用。客户机只有在[接入 macOS](../machines/xcode-and-finder.md) 期间才会出现在 Mac 自己的 usbmuxd 上。其他时候请用 `USBMUXD_SOCKET_ADDRESS=UNIX:<machine folder>/vphone-usbmuxd.sock` 让这些工具指向该虚拟机自己的 usbmuxd，虚拟机运行时 `vphone-cli vm info <name>` 会输出这个地址。
- **ping 只能到达网关。** 发往互联网的 ICMP 不会被转发，因此即使 TCP 和 UDP 正常，在客户机中运行 `ping 1.1.1.1` 也会失败。
- **吞吐量受限于 `vphone-hv`。** 每个数据包都在该进程中处理。下载和视频都能正常使用。

## 工作原理

在 `nat` 和 `tunnel` 模式下，客户机的网卡在 `vphone-hv` 内部实现。它为网关响应 DHCP、ARP 和 ping，并把客户机的每个 TCP 连接和 UDP 流转换为 Mac 上的普通套接字。这些套接字像其他 App 的套接字一样遵循 Mac 的路由表，因此接管了 Mac 默认路由的 VPN（WireGuard、Cloudflare WARP，或者以 TUN 模式运行的代理 App，如 Surge 或 Clash）会承载它们。它不需要 root 权限，不需要新的网络接口，也不需要更改 Mac 的网络设置。

## 另请参阅

- [网络](overview.md)
- [MAC 与 IP 地址](addresses.md)
- [端口转发](port-forwarding.md)
