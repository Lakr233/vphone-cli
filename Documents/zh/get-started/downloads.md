# 下载

选择要下载的 Launchpad 版本以及与之配套的 `VPhone.bundle`。如果最新版本没有已公证的 Launchpad，或者需要手动匹配版本，请参阅本页。

## 每个版本包含的文件

每个[版本](https://github.com/Lakr233/vphone-cli/releases)最多包含四个文件：

| 文件 | 内容 |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Launchpad，已由 Apple 签名和公证。有这个文件时请下载它。 |
| `vphone-launchpad-<version>.zip` | Launchpad，未经公证。首次打开时 macOS 会阻止它。 |
| `VPhone-<version>.zip` | `VPhone.bundle`（ad hoc 签名，不提交公证）。Launchpad 会替你下载并安装；只有在不使用 Launchpad、希望通过手动调用 `vphone-cli` 实现彻底无 `sudo` 时才需要自行下载。 |
| `vphone-skills-<version>.zip` | `vphone-guest-control` 智能体技能，让 Claude Code、Codex 等编程智能体操作 vphone。添加此文件之前的版本没有它。 |

要打开未经公证的版本，先打开一次，然后前往**系统设置 > 隐私与安全性**，点击**仍要打开**。

## 已公证的 Launchpad 版本

| 系列 | 已公证 | 未公证 |
| --- | --- | --- |
| 3.4 | — | 3.4.0 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |
| 2.21 | — | 2.21.0 |
| 2.20 | — | 2.20.0 |
| 2.19 | 2.19.0 | — |
| 2.18 | 2.18.0 | — |
| 2.17 | 2.17.0, 2.17.1, 2.17.2 | — |
| 2.16 | — | 2.16.0, 2.16.1 |
| 2.15 | 2.15.0 | 2.15.1, 2.15.2 |
| 2.14 | 2.14.0 | 2.14.1, 2.14.2 |
| 2.13 | 2.13.0 | 2.13.1, 2.13.2, 2.13.3, 2.13.4, 2.13.5, 2.13.6, 2.13.7, 2.13.8 |
| 2.12 | 2.12.0, 2.12.2 | 2.12.1 |
| 2.11 | 2.11.0 | — |
| 2.10 | 2.10.1 | — |
| 2.9 | 2.9.0, 2.9.1, 2.9.2 | 2.9.3, 2.9.4, 2.9.5 |
| 2.8 | 2.8.0 | — |
| 2.7 | 2.7.0 | — |
| 2.6 | 2.6.0 | 2.6.1 |
| 2.5 | 2.5.0 | 2.5.1 |
| 2.4 | 2.4.0, 2.4.1 | 2.4.2 |
| 2.3 | 2.3.0 | 2.3.1, 2.3.2 |
| 2.2 | 2.2.0, 2.2.2, 2.2.3, 2.2.4, 2.2.5 | 2.2.1 |
| 2.1 | 2.1.0, 2.1.1, 2.1.2 | 2.1.3, 2.1.4, 2.1.5, 2.1.6, 2.1.7 |
| 2.0 | 2.0.4, 2.0.5, 2.0.6, 2.0.8, 2.0.9 | — |

没有 2.0.7 和 2.10.0 版本。

## 匹配 Launchpad 与 VPhone.bundle

请使用与 Launchpad 同一系列的 `VPhone.bundle`。系列是版本号的前两个数字：Launchpad 3.4.0 属于 3.4 系列，可以与任何 `VPhone.bundle` 3.4.x 配合使用。

| Launchpad | VPhone.bundle |
| --- | --- |
| 3.4.x | 3.4.x |
| 3.3.x | 3.3.x |
| 3.2.x | 3.2.x |
| 3.1.x | 3.1.x |
| 3.0.x | 3.0.x |
| 2.21.x | 2.21.x |
| 2.20.x | 2.20.x |
| 2.19.x | 2.19.x |
| 2.18.x | 2.18.x |
| 2.17.x | 2.17.x |
| 2.16.x | 2.16.x |
| 2.15.x | 2.15.x |
| 2.14.x | 2.14.x |
| 2.13.x | 2.13.x |
| 2.12.x | 2.12.x |
| 2.11.x | 2.11.x |
| 2.10.x | 2.10.x |
| 2.9.x | 2.9.x |
| 2.8.x | 2.8.x |
| 2.7.x | 2.7.x |
| 2.6.x | 2.6.x |
| 2.5.x | 2.5.x |
| 2.4.x | 2.4.x |
| 2.3.x | 2.3.x |
| 2.2.x | 2.2.x |
| 2.1.x | 2.1.x |
| 2.0.x | 2.0.x |

在同一系列中，请安装最新的 `VPhone.bundle`。补丁版本只修复问题，不会改变 Launchpad 与 bundle 的配合方式。

从 3.0 起，Launchpad 只接受与自己同一系列的 `VPhone.bundle`。Launchpad 3.4.y 可以与所有 `VPhone.bundle` 3.4.x 配合使用，并拒绝其他任何系列，无论更旧（3.3、3.2、3.1、3.0 和 2.x）还是更新（3.5 及以后）。Launchpad 2.21 及更早版本只检查最低版本，因此可能会列出并提供 3.x 的 `VPhone.bundle`。不要在这些版本中安装它；请先更新 Launchpad。

> [!NOTE]
> Launchpad 不会自动更新。请从版本页面下载新版本，替换旧的 App。

### 把虚拟机迁移到新系列

换用新系列的 Launchpad 后，你的虚拟机和其中的数据都还在，但 Launchpad 不会启动它们，因为每台虚拟机仍绑定到旧系列的 `VPhone.bundle`。

1. 在 **Core Bundle**（核心 Bundle）中安装新的 `VPhone.bundle`。
2. 在 **Machines**（虚拟机）中选中一台或多台已停止的虚拟机，在菜单的 **Maintenance**（维护）中选择 **Change Core Bundle…**（更改核心 Bundle…）。
3. 选择新版本，保持 **Update guest environment**（更新客户机环境）打开，然后点击 **Apply**（应用）。客户机内部的修复只有通过这次更新才会生效。

也可以在命令行中对每台已停止的虚拟机运行：`vphone-launchpad-cli vm set-bundle <name> <version> --update-environment`。

## 近期系列新增的内容

| 系列 | 新增 | 说明 |
| --- | --- | --- |
| 3.4 | 更新 `VPhone.bundle` 后保留虚拟机模板：模板会就地升级，无需下载或重新恢复。读取已保存的客户机状态时，用多个 CPU 核心同时加载内存。 | Launchpad 3.4 需要 3.4 的 bundle。它无法加载 3.3 及更早版本保存的客户机状态；请正常启动虚拟机。 |
| 3.3 | 可以通过 USB 把运行中的虚拟机连接到 Mac，供 Xcode 和访达使用；支持磁盘位于另一台计算机上的虚拟机；Mac 键盘重新可用；窗口能显示 iOS 27.3 的画面。可以在搭载 M1 的 Mac 上运行。 | Launchpad 3.3 需要 3.3 的 bundle。 |
| 3.2 | 支持搭载 M2 或更新芯片的 Mac，并新增热快照、网络弱网调节、蜂窝/气压计/WebGPU 支持以及 Hypervisor 与恢复可靠性修复。 | Launchpad 3.2 需要 3.2 的 bundle。 |
| 3.1 | `vphone-cli` 以你的身份创建和更新虚拟机，不需要 `sudo`。 | Launchpad 3.1 需要 3.1 的 bundle。 |
| 3.0 | 只有一种配置：`vphone-hv`，SIP 保持完全启用。需要搭载 M3 或更新芯片、运行 macOS 15.2 或更新版本的 Mac。请参阅[宿主机设置](host-setup.md)。 | Launchpad 3.0 需要 3.0 的 bundle。搭载 M1 或 M2 的 Mac 需要更新的版本。 |
| 2.15 | HomeView | 请将 Launchpad 2.15 与同系列的 bundle 搭配使用，这样 New Machine 会为 `HomeAccessory17,1` 和 `HomeAccessory17,2` 选择 `homeview` 预设。 |
| 2.14 | 从文件载入补丁预设：预设选择器中的 **Other…**，或 `--preset <path>` | Launchpad 2.14 需要 2.14 的 bundle。 |
| 2.13 | Apple TV 4K（第 4 代） | 请将 Launchpad 2.13 与同系列的 bundle 搭配使用，这样 New Machine 会为 `AppleTV18,1` 选择 `tvos-4k` 预设。 |

## 2.x 版本

3.0 和 3.1 只能在搭载 M3 或更新芯片的 Mac 上运行。3.2 也能在 M2 上运行，3.3.0 及更新版本还能在 M1 上运行，因此不再有 Mac 必须使用 2.x。2.x 版本连同其 Launchpad 和 `VPhone.bundle` 仍保留在[版本页面](https://github.com/Lakr233/vphone-cli/releases)上，并需要按 [2.21 手册中的宿主机设置](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/zh/get-started/host-setup.md)放宽 SIP。

2.x 创建的虚拟机能在 3.x 所支持的任何 Mac 上用 3.x 启动。在 Launchpad 中，请先[把每台虚拟机绑定到与 Launchpad 同一系列的 bundle](#把虚拟机迁移到新系列)；Launchpad 不会启动绑定到 2.x bundle 的虚拟机。2.x 设为使用 Apple 启动 ROM 的虚拟机会改用 bundle 自带的 OpenAVB 和 OpenSEP 启动。设为 `bridged` 网络的虚拟机会改用 NAT，并通过 DHCP 获取地址；3.x 已不再提供桥接网络。在 3.3 及更早版本中，模板按系列区分，3.x 不会复用 2.x 的模板，3.3 也不会复用 3.2 的模板。从 3.4 起，创建虚拟机时会先升级较早版本留下的匹配[模板](../storage/templates.md)，只有无法升级时才构建新模板。

## 1.x 版本

1.x 创建的虚拟机无法在 2.x 中启动。1.x 请参阅 [1.0.14 版本](https://github.com/Lakr233/vphone-cli/releases/tag/1.0.14)。

## 另请参阅

- [快速开始](quick-start.md)
- [Core Bundle](../launchpad/core-bundles.md)
- [Launchpad 命令行](../launchpad/launchpad-cli.md)
