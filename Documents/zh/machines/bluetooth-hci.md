# 蓝牙 HCI 传输

硬件蓝牙为客户机的 `bluetoothd` 提供真实的蓝牙控制器：插在 Mac 上的 USB 蓝牙适配器，在虚拟机运行期间交给这一台虚拟机使用。客户机随后通过该适配器的无线电进行扫描、配对和连接。Mac 的内置蓝牙无法使用。向耳机的音乐流式传输（A2DP）可以正常工作。通话和耳机麦克风等经由 SCO 或等时链路的语音音频不传输。

客户机中的 shim 监听一个只有以 root 运行的 `vphoned` 才能访问的客户机套接字。`vphone-hv` 通过客户机隧道连接它，与 `--api-listen` 无关，并在客户机与适配器之间传递每个数据包。客户机中的 App 无法访问该套接字，也不会向宿主机网络暴露任何内容。

它要求客户机是 iOS 26 或更高版本的 iPhone，并需要一个标准的 USB 蓝牙适配器。默认关闭，未启用时客户机不受影响。

它不能与 `system-bluetoothd-cfw-btvc_le_connection` 同时选择；安装程序会拒绝这一组合，因此请用 `fw set-patches` 屏蔽不需要的那个。

## 开启

1. 为这台机器选择补丁。这会屏蔽冲突的蓝牙补丁并允许该传输：

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
   ```

2. 写入客户机磁盘：

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. 为这台机器开启硬件蓝牙，或在创建时给 `vm create` 加上 `--hardware-bluetooth`：

   ```sh
   vphone-cli vm config myphone --hardware-bluetooth
   ```

插入适配器并启动机器。`vm info myphone` 会显示 `hardware bluetooth: on`。

## 启动时选择适配器

机器启动前，`vphone-hv` 会查找 USB 蓝牙适配器。它只读取 USB 注册表，绝不会占用 macOS、驱动程序或其他进程正在使用的适配器。

- 只有一个空闲适配器：机器使用它启动。
- 有多个适配器且至少一个空闲：会弹出窗口询问使用哪一个。正在使用的适配器会显示出来，但不能选择。
- 没有适配器，或所有适配器都在使用中：会弹出窗口询问是否在没有蓝牙的情况下启动。选择“取消”则不会启动机器。

使用 `--headless` 启动的机器从不询问。它按固定顺序使用第一个空闲适配器；没有空闲适配器时，启动会失败并说明原因。

要在没有它的情况下启动，请用 `vphone-cli vm config myphone --no-hardware-bluetooth` 关闭。

## 已测试的适配器

| 适配器 | USB ID | 蓝牙 | 测试内容 |
| --- | --- | --- | --- |
| UGREEN USB 蓝牙 5.3 适配器（Actions 控制器） | `10d7:b012` | 5.3 | 扫描、配对并连接耳机 |
| 通用 CSR8510 A10 | `0a12:0001` | 4.0 | 扫描、配对并连接耳机 |

其他标准 USB 蓝牙适配器也可能可用，但在真机客户机上验证过的只有这两款。

## 拔出适配器

拔出适配器会停止客户机中的蓝牙并关闭连接。重新插入同一个适配器后，客户机在重新连接时会再次使用它，无需重启机器。

## 通过 TCP 使用控制器

客户机也可以不用适配器，而是使用一个通过 TCP 传输 H4 的控制器。按上文开启硬件蓝牙，然后在启动机器时指定控制器：

```sh
vphone-cli vm launch myphone --bluetooth-tcp 127.0.0.1:6402
```

该选项只对这一次启动有效。IPv6 地址要写在方括号中，例如 `[::1]:6402`。

> [!WARNING]
> 该连接不加密，并且会传输配对密钥。请使用这台 Mac 上或可信网络中的控制器。

如果连不上控制器，客户机仍会启动，只是没有蓝牙，`vphone-hv` 会继续重试。不会有窗口提示。原因写在 `vm launch` 的输出中；使用 `--detach` 时，写在日志文件中，路径会打印出来：

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

已用 iOS 27.2 的 iPhone 客户机和同一台 Mac 上的模拟控制器测试：数据包可以双向传输。尚未用真实的控制器测试过。RootCanal 目前无法直接使用。

## 捕获文件

要记录通信内容，请开启捕获。它在下次启动时生效：

```sh
vphone-cli vm config myphone --bluetooth-capture
```

机器运行期间，`vphone-hv` 把客户机与适配器之间的每个数据包写入机器文件夹中的 `bluetooth-hci.btsnoop`。可以用 Wireshark 打开。该文件包含全部 HCI 流量，包括配对密钥和加密密钥，因此只有启动机器的用户可以读取（权限 0600）。机器每次启动时都会重新创建该文件，同一次运行中客户机重启后会继续追加。用 `--no-bluetooth-capture` 关闭捕获；关闭捕获时不会写入任何文件。

## 关闭

1. 恢复原来的补丁并屏蔽该传输：

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
   ```

2. 写入客户机：

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. 关闭硬件蓝牙：

   ```sh
   vphone-cli vm config myphone --no-hardware-bluetooth
   ```

这会恢复原版 `bluetoothd`，并从客户机中移除传输库。

实现细节请参阅 [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md)。

## 另请参阅

- [创建与运行虚拟机](create-and-run.md)
- [软件包环境](package-environment.md)
