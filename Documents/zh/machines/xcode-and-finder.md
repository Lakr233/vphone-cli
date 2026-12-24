# Xcode 与访达

客户机的 USB 端口只存在于 `vphone-hv` 内部，因此运行中的客户机本身不会出现在访达、Xcode 或 `xcrun devicectl list devices` 中。Mac 上的 USB/IP 客户端可以把它接入 macOS，之后 macOS 会像对待用线缆连接的 iPhone 一样对待客户机。Launchpad 只需点按一下即可完成同样的操作，并会替你安装客户端，见[USB 连接](../launchpad/usb-connection.md)。本页介绍在终端中的做法。

## 准备工作

- 已正常启动的客户机。DFU 模式下和恢复过程中无法使用。
- 适用于 macOS 的 USB/IP 客户端。vphone 不包含客户端。已使用 [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0 测试，这是另一位开发者的已签名 App，运行时不需要 root，也不需要内核扩展。
- 接入客户机时，Mac 需处于解锁状态。屏幕锁定时，macOS 不会设置 Xcode 和 `devicectl` 所用的网络接口。如果它们找不到客户机，请解锁 Mac，然后断开客户机并重新接入。
- 要从 Xcode 运行 App，客户机需要打开开发者模式。强制执行 Restricted Execution Mode 的客户机无法使用它；见 [Cryptex](cryptexes.md)。使用 `minimal` 或 `watchos` 预设的机器，在 3.0 至 3.3.2 版本中无法在“设置”中打开它。
- 如果 `devicectl` 或 Xcode 无法挂载开发者磁盘映像并报告 `0xe800010f`，需要 `VPhone.bundle` 3.4 或更新版本。用新的 bundle 启动机器即可，机器的数据和补丁保持不变。

## 接入客户机

1. 开放客户机的 USB 设备。命令会输出端口以及客户端要运行的命令：

   ```sh
   vphone-cli vm usbip myphone --state on
   ```

2. 在 30 秒内运行客户端，并让它保持运行：

   ```sh
   /path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p <port> attach --busid 1-1
   ```

3. 当访达、Xcode 或 `xcrun devicectl manage pair --device <UDID>` 要求配对时进行配对。解锁客户机，并在其中轻点**信任**。

仍处于“设置助理”中的客户机会立即配对，不会询问。

要断开，请按 Control-C 停止客户端，或运行 `vphone-cli vm usbip myphone --state off`。`vphone-cli vm usbip myphone` 会输出当前状态。

## 客户机接入期间

- 该虚拟机自己的 usbmuxd（`vphone-usbmuxd.sock`）会把客户机报告为已断开，经由它的连接也会结束。使用 `USBMUXD_SOCKET_ADDRESS` 的工具在你断开接入后可以再次找到客户机。`vphone.sock` 和 Launchpad 不受影响。
- macOS 会添加客户机的 USB 网络接口，与连接 iPhone 时相同。
- 如果客户机重新启动或停止，客户端会失去它并退出。客户机不会自动再次接入；请重复上述步骤。

## 安全性

USB/IP 没有密码。因此 `vphone-hv` 只在你要求时监听，只监听 `127.0.0.1`，最多 30 秒，且只接受一个客户端。它只接受以你的用户身份运行的程序。

## 尚未测试

- 访达和 Xcode 的窗口。已测试 Mac 的 usbmuxd、`devicectl` 和 `xctrace`。

## 另请参阅

- [创建与运行](create-and-run.md)
- [Xcode 或 Instruments 把客户机列为离线](../help/troubleshooting.md#xcode-或-instruments-把客户机列为离线)
- [端口转发](../networking/port-forwarding.md)
