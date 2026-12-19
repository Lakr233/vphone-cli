# 网络上的名称

本页介绍两个名称：客户机自己的 `.local` 名称，以及客户机解析出的这台 Mac 的 `.local` 名称。

## 客户机的名称（mDNS）

默认关闭。它设置客户机通告的名称：

```sh
vphone-cli vm config <name> --mdns on
```

| 设置 | 作用 |
| --- | --- |
| `--mdns on` | 客户机响应 `<vm-name>.local`。虚拟机名称中字母和数字以外的字符都会变成连字符：`ipad_pro.13` 会变成 `ipad-pro-13.local`。 |
| `--mdns <name>` | 客户机响应你指定的其他名称。 |
| `--mdns off` | 恢复客户机自己的名称。 |

客户机只在 `vphone-hv` 内部它自己的网络上通告该名称，Mac 并不加入这个网络，因此 `<name>.local` 在 Mac 上无法解析。要从 Mac 访问客户机上的服务，请使用[端口转发](port-forwarding.md)。`iproxy` 等 USB 工具通过该虚拟机自己的 usbmuxd 访问客户机；见[隧道模式](tunnel.md#限制)。

`vm rename` 会重命名由 `--mdns on` 根据虚拟机名称生成的名称；你手动指定的名称保持不变。

每次 `vphone-hv` 连接时，vphoned 都会在客户机的网络设置中设置该名称（`LocalHostName`），客户机的 mDNSResponder 会在客户机的网络上通告该名称。

## 客户机中这台 Mac 的名称

默认开启。在 `nat` 和 `tunnel` 模式下，客户机会立即把这台 Mac 的 mDNS 名称（`scutil --get LocalHostName` 加上 `.local`）解析为网关，默认为 `192.168.127.1`。连接它会到达 Mac 的回环地址（`127.0.0.1`），就像 QEMU 和 VirtualBox 中的 `10.0.2.2` 一样。

撤回该名称：

```sh
vphone-cli vm config <name> --mac-name off
```

查看客户机的解析器返回什么，以及每个地址能否连接：

```sh
vphone-launchpad-cli guest rpc <name> network.resolve '{"host":"<Mac>.local","family":"ipv4","port":8000}'
```

### 为什么需要它

如果只依靠 mDNS，客户机无法解析这台 Mac 的名称：它唯一的网络是 `vphone-hv` 内部的那个网络，而 Mac 不会在那里通告自己的名称。

vphoned 会把该名称作为本地记录注册到客户机自己的 mDNSResponder 中，效果类似 `/etc/hosts` 中的一行：它会立即用这一个地址回答 IPv4 查询，既不询问网络，也不使用已缓存的答案。每次 `vphone-hv` 连接时它都会这样做，vphoned 启动时也会再做一次，因此重启后在 App 运行之前名称就已就绪。客户机的系统宗卷是只读的，因此不会编辑 `/etc/hosts` 本身，也不会在任何网络上进行通告。IPv6 查询仍交给 mDNS。

## 另请参阅

- [网络](overview.md)
- [MAC 与 IP 地址](addresses.md)
- [隧道模式](tunnel.md)
