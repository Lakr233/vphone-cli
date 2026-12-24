# USB 连接

Launchpad 可以通过 USB 把运行中的虚拟机连接到 Mac，访达和 Xcode 可以像使用数据线连接的 iPhone 那样使用它。从 Xcode 运行 App 需要什么、虚拟机连接期间有哪些变化，以及如何在终端中完成同样的操作，见[Xcode 与访达](../machines/xcode-and-finder.md)。

## 连接与断开

1. 启动虚拟机，等待主屏幕出现。连接时，Mac 需处于解锁状态。
2. 在 Launchpad 中，从虚拟机的菜单选择**通过 USB 连接**，或点按检查器中 **USB 连接**旁边的**连接**。
3. 首次使用时，Launchpad 会提示安装下文介绍的 USB 客户端。点按**安装**，安装完成后虚拟机随即连接。
4. 如果客户机询问是否信任这台 Mac，请解锁客户机并轻点**信任**。

选择**断开 USB 连接**即可断开。客户机重新启动或停止时，以及退出 Launchpad 时，连接也会断开。Launchpad 不会自动重新连接。可以同时连接多台虚拟机。

## USB 客户端

macOS 只允许具有特定授权的程序添加 USB 控制器，该授权由 Apple 逐个授予开发者。Karolis Stasaitis 开发的 App [usbip](https://github.com/karstx/usbip-macos) 具有该授权。它是独立的项目，不属于 vphone。

点按**安装**后，Launchpad 会从开发者的 GitHub 发布页下载 usbip 0.1.0，检查文件的 SHA-256 摘要、开发者的签名和 Apple 的公证，然后仅为你的用户账户安装到 `~/Library/Application Support/vphone-launchpad/USBClient`。安装不需要管理员密码。如果“应用程序”文件夹中已有 usbip 0.1.0，Launchpad 会使用那一份。

每次启动 usbip 前，Launchpad 都会再次检查签名。usbip 仅在有虚拟机连接时运行，不会在登录时打开。

要移除 Launchpad 安装的副本，请先断开所有虚拟机，然后在“主机设置”中点按 **USB 客户端**旁边的**移除**。

## 无法连接时

- **需要较新的核心 Bundle：** [更改虚拟机的 Core Bundle](core-bundles.md)，然后重新启动虚拟机。
- **“通过 USB 连接”显示为灰色：** 客户机尚未完成启动、已暂停或处于 DFU 模式。将指针停在该菜单项上可查看原因。
- **macOS 不允许 USB 客户端运行：** 打开“系统设置 > 隐私与安全性”，允许 usbip，然后重新连接。
- **已连接，但 Xcode 或 `devicectl` 找不到客户机：** 见[准备工作](../machines/xcode-and-finder.md#准备工作)。通常的原因是连接虚拟机时 Mac 屏幕已锁定。
- **其他情况：** 客户端的输出保存在 `~/Library/Logs/vphone-launchpad/<name>-usb.log`。

## 另请参阅

- [Xcode 与访达](../machines/xcode-and-finder.md)
- [Core Bundle 与本地构建](core-bundles.md)
