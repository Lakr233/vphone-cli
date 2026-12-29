# Xcode 与访达

通过 USB/IP 把运行中的客户机接入 Mac 后，macOS 会像对待用数据线连接的 iPhone 一样对待它：访达、Xcode 和 `xcrun devicectl list devices` 都可以使用它。如果不接入，客户机不会出现在这些地方，因为它的 USB 端口只存在于 `vphone-hv` 内部。

在 Launchpad 中，只需点按一下即可完成，见[USB 连接](../launchpad/usb-connection.md)。本页介绍在终端中的步骤，以及两种方式都适用的内容。

## 准备工作

- 已正常启动的客户机。DFU 模式下和恢复过程中无法使用。
- USB/IP 客户端。vphone 不包含客户端。请使用 [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0，vphone 就是用这个版本测试的。它是另一位开发者的已签名 App，不需要 root，也不需要内核扩展。
- 接入客户机时，Mac 需处于解锁状态。屏幕锁定时，macOS 不会设置 Xcode 和 `devicectl` 所用的网络接口。如果它们找不到客户机，请解锁 Mac，然后断开客户机并重新接入。
- 要从 Xcode 运行 App，客户机需要打开开发者模式。强制执行 Restricted Execution Mode 的客户机无法使用它；见 [Cryptex](cryptexes.md)。
- 如果 `devicectl` 或 Xcode 无法挂载开发者磁盘映像并报告 `0xe800010f`，需要 `VPhone.bundle` 3.4 或更新版本。用新的 bundle 启动机器即可。这项修复针对 iOS 26.6.2。使用 `ideviceimagemounter` 需要 3.5.1 或更新版本，已在 iOS 26.4 和 27.3 上测试。

## 接入客户机

1. 开放客户机的 USB 设备。命令会输出端口以及客户端要运行的命令：

   ```sh
   vphone-cli vm usbip myphone --state on
   ```

2. 在 30 秒内运行客户端，并让它保持运行：

   ```sh
   /path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p <port> attach --busid 1-1
   ```

3. 当访达、Xcode 或 `xcrun devicectl manage pair --device <UDID>` 要求配对时进行配对。解锁客户机，并在其中轻点**信任**。仍处于“设置助理”中的客户机会立即配对，不会询问。

要断开，请按 Control-C 停止客户端，或运行 `vphone-cli vm usbip myphone --state off`。`vphone-cli vm usbip myphone` 会输出当前状态。

## 客户机接入期间

- 该虚拟机自己的 usbmuxd（`vphone-usbmuxd.sock`）会把客户机报告为已断开，经由它的连接也会结束。使用 `USBMUXD_SOCKET_ADDRESS` 的工具在你断开接入后可以再次找到客户机。`vphone.sock` 和 Launchpad 不受影响。
- macOS 会添加客户机的 USB 网络接口，与连接 iPhone 时相同。
- 如果客户机重新启动或停止，连接会结束。客户机不会自动再次接入。

已在客户机接入时测试过 Mac 的 usbmuxd、`devicectl` 和 `xctrace`。访达和 Xcode 的窗口尚未测试。

## 安全性

USB/IP 没有密码。因此 `vphone-hv` 只在你要求时监听，只监听 `127.0.0.1`，最多 30 秒，且只接受一个客户端。它只接受以你的用户身份运行的程序。

## 另请参阅

- [USB 连接](../launchpad/usb-connection.md)
- [创建与运行](create-and-run.md)
- [Xcode 或 Instruments 把客户机列为离线](../help/troubleshooting.md#xcode-或-instruments-把客户机列为离线)
- [端口转发](../networking/port-forwarding.md)
