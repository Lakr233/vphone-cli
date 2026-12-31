# 下载

选择要下载的 Launchpad 版本以及与之配套的 `VPhone.bundle`。如果最新版本没有已公证的 Launchpad，或者需要手动匹配版本，请参阅本页。

## 每个版本包含的文件

每个[版本](https://github.com/Lakr233/vphone-cli/releases)最多包含四个文件：

| 文件 | 内容 |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Launchpad，已由 Apple 签名和公证。有这个文件时请下载它。 |
| `vphone-launchpad-<version>.zip` | Launchpad，未经公证。首次打开时 macOS 会阻止它。 |
| `VPhone-<version>.zip` | `VPhone.bundle`（ad hoc 签名，未经公证）。Launchpad 会替你下载并安装。只有在[不通过 Launchpad 使用 `vphone-cli`](host-setup.md#管理员密码) 时才需要自行下载。 |
| `vphone-skills-<version>.zip` | `vphone-guest-control` 智能体技能，让 Claude Code、Codex 等编程智能体操作 vphone。 |

要打开未经公证的版本，先打开一次，然后前往**系统设置 > 隐私与安全性**，点击**仍要打开**。

## 已公证的 Launchpad 版本

| 系列 | 已公证 | 未公证 |
| --- | --- | --- |
| 3.6 | 3.6.0 | — |
| 3.5 | 3.5.1 | 3.5.0 |
| 3.4 | 3.4.0, 3.4.3, 3.4.6, 3.4.7 | 3.4.1, 3.4.2, 3.4.4, 3.4.5 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |

1.x 和 2.x 已弃用。请参阅[旧版本](../legacy/versions.md)。

## 匹配 Launchpad 与 VPhone.bundle

请使用与 Launchpad 同一系列的 `VPhone.bundle`。系列是版本号的前两个数字：Launchpad 3.5.0 可以与任何 `VPhone.bundle` 3.5.x 配合使用，并拒绝其他任何系列，无论更旧还是更新。

在同一系列中，请安装最新的 `VPhone.bundle`。补丁版本只修复问题，不会改变 Launchpad 与 bundle 的配合方式。

### 更新 Launchpad

从 3.4.3 起，经过公证的 Launchpad 可以更新自身。在 App 菜单中选择**检查更新…**，然后点击**更新并重新打开**。Launchpad 只在你选择此项时检查，不会自行检查。只有新版本经过公证，并且与你现有的 App 使用同一个 Developer ID 签名时，才会安装。

如果你使用的是 3.4.2 或更早的版本，或者未经公证的 Launchpad，请从版本页面下载新版本，手动替换旧的 App。

### 把虚拟机迁移到新系列

换用新系列的 Launchpad 后，你的虚拟机和其中的数据都还在，但 Launchpad 不会启动它们，因为每台虚拟机仍绑定到旧系列的 `VPhone.bundle`。

1. 在 **Core Bundle**（核心 Bundle）中安装新的 `VPhone.bundle`。
2. 在 **Machines**（虚拟机）中选中一台或多台已停止的虚拟机，在菜单的 **Maintenance**（维护）中选择 **Change Core Bundle…**（更改核心 Bundle…）。
3. 选择新版本，保持 **Update guest environment**（更新客户机环境）打开，然后点击 **Apply**（应用）。客户机内部的修复只有通过这次更新才会生效。

也可以在命令行中对每台已停止的虚拟机运行：`vphone-launchpad-cli vm set-bundle <name> <version> --update-environment`。

3.4 无法加载用 3.3 或更早版本保存的客户机状态；请正常启动虚拟机。

## 近期系列新增的内容

| 系列 | 新增 |
| --- | --- |
| 3.7 | 恢复 `bridged` 网络：客户机通过 Launchpad helper 启动的 root `vphone-vmnet-relay` 加入主机局域网。`vphone-hv` 仍然不提权。 |
| 3.5 | 支持同一子网内运行中的虚拟机直接二层互通（包含 Bonjour 与 IPv6 链路本地流量，支持虚拟 Apple Watch 与虚拟 iPhone 配对），自动分配互不冲突的 DHCP 租约，并新增 `--nat-peers off` / **访问其他虚拟机**隔离开关。 |
| 3.4 | 更新 `VPhone.bundle` 后就地升级虚拟机[模板](../storage/templates.md)，无需下载或重新恢复。读取已保存的客户机状态时，用多个 CPU 核心同时加载。 |
| 3.3 | 可以在所有 Apple Silicon Mac 上运行，包括 M1。[通过 USB 把运行中的虚拟机连接到 Mac](../launchpad/usb-connection.md)，供 Xcode 和访达使用；支持[磁盘位于另一台计算机上](../storage/remote-disks.md)的虚拟机；Mac 键盘重新可用；窗口能显示 iOS 27.3 的画面。 |
| 3.2 | 可以在 M2 上运行。新增热快照、网络调节，以及蜂窝网络、气压计和 WebGPU 支持。 |
| 3.1 | `vphone-cli` 以你的身份创建和更新虚拟机，不需要 `sudo`。 |
| 3.0 | 所有虚拟机都在 `vphone-hv` 中运行，SIP 保持完全启用。需要搭载 M3 或更新芯片的 Mac。 |

## 另请参阅

- [快速开始](quick-start.md)
- [Core Bundle](../launchpad/core-bundles.md)
- [Launchpad 命令行](../launchpad/launchpad-cli.md)
