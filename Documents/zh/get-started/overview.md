# 概览

vphone-cli 在 Apple Silicon Mac 上运行虚拟 iPhone，适用于安全研究、逆向工程和调试。本页介绍它能做什么、Mac 需要满足哪些条件，以及各个程序分别负责什么。

> [!WARNING]
> - 本项目纯属学术研究，从未有过任何盈利，也不接受任何形式的捐赠。
> - 请勿售卖本项目。vphone-cli 可在本项目的 GitHub Releases 免费下载。
> - 本项目从未发行或授权发行任何加密货币或代币。任何以本项目名义发行、推广或声称与本项目有关的加密货币或代币，均属诈骗。

![在 macOS 上运行的虚拟 iPhone](../../demo.jpeg)

## 功能

- **图形窗口**：在 Mac 上操作虚拟 iPhone 的屏幕，浏览 App 和文件，截屏和录屏。
- **Xcode 与访达**：通过 USB 把运行中的虚拟机连接到 Mac，就像用数据线连接的 iPhone。见[USB 连接](../launchpad/usb-connection.md)。
- **自定义固件**：系统已预先打好补丁，可以安装[软件包环境](../machines/package-environment.md)。
- **备份与克隆**：导出、导入和克隆虚拟机。
- **自动化 API**：可选的本机 HTTP 和 WebSocket 接口。见[自动化 API](../machines/automation-api.md)。
- **无需额外依赖**：运行时不需要 Xcode、Python 或 Homebrew。

## 系统要求

- 一台实体 Apple Silicon Mac，运行 macOS 26 或更新版本（已测试与支持；旧版本 macOS 不受支持）。无法在 macOS 虚拟机中使用。
- 足够的磁盘空间。每台虚拟机默认使用 64 GB 虚拟磁盘，固件另外占用空间。
- 网络连接。恢复系统时需要在线获取签名票据。
- 无需更改宿主机安全设置。系统完整性保护（SIP）保持完全启用，不用进入 macOS 恢复环境。请参阅[宿主机设置](host-setup.md)。

## 四个程序

| 程序 | 作用 |
| --- | --- |
| `vphone-hv` | 虚拟机与窗口进程。它基于 Apple 公开的 `Hypervisor.framework` 运行客户机。源代码见 [`VPhoneHypervisor`](../../../VPhoneHypervisor/README.md)。 |
| `vphone-launchpad` | Mac App，负责下载和安装 `VPhone.bundle` 并管理虚拟机。单独发布。 |
| `vphone-cli` | 准备固件、打补丁、恢复系统、管理虚拟机。 |
| `vphoned` | 虚拟机中的控制服务。窗口中的功能和 API 都通过它实现。 |

`vphone-cli`、`vphone-hv` 和 `vphoned` 一起包含在 `VPhone.bundle` 中。Launchpad 通过该 bundle 中的 `vphone-cli` 管理每台虚拟机；你也可以在终端中直接运行 `vphone-cli`。

## 另请参阅

- [快速开始](quick-start.md)
- [宿主机设置](host-setup.md)
- [下载](downloads.md)
- [创建与运行虚拟机](../machines/create-and-run.md)
