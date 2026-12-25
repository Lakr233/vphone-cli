# 固件兼容性

哪些客户机固件与 cloudOS 的组合已知可以启动。为新虚拟机选择版本之前，或者创建失败、想知道该组合是否测试过时，请查看本页。只想看当前 bundle 的结果，请参阅[3.x 的测试结果](#3x-的测试结果)。

要查看当前目录在你的 Mac 上提供哪些版本，请运行：

```sh
vphone-cli fw catalog
```

## 已测试的环境

以下是用原生 JB 流程完整运行的记录。没有日期或日期早于 2026-12-19 的行，都是 3.0 之前的结果。那个时期的更多结果见[旧版固件测试结果](../legacy/firmware-results.md)。

| 验证来源 | iPhone 恢复 IPSW | PCC/cloudOS IPSW | 观察结果 |
| --- | --- | --- | --- |
| PR #486 | `17,3_26.6.2_23G90` | `26.4-23E5207q` | JB 补丁、恢复、CFW、启动、vphoned ping |
| PR #486 | `17,3_27.0_24A435` | `26.4-23E5207q` | JB 补丁、恢复、CFW、启动、vphoned ping |
| Launchpad CLI | `17,3_27.3_24C69` | `27.2-24B115` | standard 预设（2026-12-16）：基于 cloudOS 27.2 种子内核的 kernelcache 组合、恢复、CFW、初始化设置、启动、vphoned；已检查主屏幕、设置、Safari 与 SplashBoard `type 16` `.ktx` 读取，仅通过客户机截图（也已在 `26.4-23E5207q` 上配合 `dyld-boot-iomfb_swapend` 和 `system-backboardd-boot-wirelessperception_lookup` 验证） |
| Launchpad CLI | `17,3_27.0.1_24A446` | `27.2-24B115` | standard 预设（2026-12-01）：基于 cloudOS 27.2 种子内核的 kernelcache 组合、恢复、CFW、启动、vphoned；打开 556 个 type 16 文件，并用 `files.read` 读取 SplashBoard 快照；仅限 standard 预设 |
| 研究主板 | `17,3_26.6_23G71` | `26.6-23G71` | 从 CLI 使用 standard 和 Minimal 预设，从 Launchpad 使用 standard 预设（2026-10-20）：转换设备树和 SEP、kernelcache 组合、恢复、CFW、启动、vphoned ping |
| 研究主板 | `17,3_26.5_23F77` | `26.5-23F75` | 从 CLI 使用 standard 预设（2026-10-20）：GPU 驱动取自临时 cloudOS 恢复、kernelcache 组合、恢复、CFW、启动、vphoned ping |
| 研究主板 | `17,3_26.4_23E246` | `26.4-23E244` | 从 CLI 使用 standard 预设（2026-10-20）：GPU 驱动取自临时 cloudOS 恢复、kernelcache 组合、恢复、CFW、启动、vphoned ping |
| 研究主板 | `Apple_Vision_Pro_27.2.1_24N124` | `27.2-24B115` | 从 CLI 使用 `visionos` 预设（2026-12-23）：基于 cloudOS 27.2 内核的 kernelcache 组合、恢复、CFW、启动、vphoned；VM 窗口显示主视图，可在“设置”中点按和拖动滚动。在 cloudOS 26.4 上窗口没有画面 |
| 研究主板 | `Watch7,18_27.2_24S116` | `27.2-24B115` | 从 Launchpad 的 CLI 使用 `watchos` 预设（2026-11-24）：基于 cloudOS 27.2 内核的手表 kernelcache 组合、恢复、CFW、启动、vphoned ping |
| 研究主板 | `Watch7,18_26.4_23T240` | `26.4-23E244` | 从 CLI 和 Launchpad 使用 `watchos` 预设（2026-10-20）：手表 kernelcache 组合、恢复、启动、vphoned ping |
| 研究主板 | `11,6_18.7.2_22H124` | `18.7.2-22H43` | 从 CLI 使用 Minimal 预设（2026-10-21）：GPU 驱动取自临时 cloudOS 恢复，iOS 18 kernelcache 组合通过 ssh 由 macOS 15.6.1 的 kmutil 链接、恢复、启动、vphoned ping；已检查屏幕、锁定屏幕、解锁和主屏幕手势。2026-12-23 又在 macOS 27.3.1 主机上检查：`vphone-cli` 自行获取 macOS 15.6.1 的 kmutil，不经 ssh 链接组合，恢复、启动、vphoned；已检查设置助理、“设置”和 Safari 浏览器 |
| 研究主板 | `11,6_18.1_22B83` | `18.1-22B83` | 从 CLI 使用 Minimal 预设（2026-10-21）：GPU 驱动取自临时 cloudOS 恢复，kernelcache 组合通过 ssh 由 macOS 15.6.1 的 kmutil 链接、恢复、启动、vphoned；已检查“你好”屏幕、锁定屏幕、解锁和主屏幕手势 |
| 研究主板 | `11,6_18.5_22F76` | `18.5-22F76` | 从 CLI 使用 Minimal 预设（2026-10-21）：GPU 驱动取自临时 cloudOS 恢复，kernelcache 组合通过 ssh 由 macOS 15.6.1 的 kmutil 链接、恢复、启动、vphoned；已检查锁定屏幕、解锁和主屏幕手势 |
| 研究主板 | `11,6_18.6_22G86` | `18.6-22G86` | 从 Launchpad 的 CLI 使用 standard 预设（2026-10-24）：kernelcache 组合（缓存）、恢复、CFW、启动、vphoned、“你好”屏幕；在允许两个 Frida 补丁的情况下，Frida 17.24.3 的 attach、spawn、Interceptor 和 Stalker 均可用 |

### 使用哪个 cloudOS

请使用 `fw catalog` 为该版本推荐的 cloudOS：

| 客户机版本 | cloudOS |
| --- | --- |
| iOS 18.6.2、26.0 和 26.1 | 26.1 |
| iOS 26.2 | 26.2 |
| iOS 26.3 | 26.3 |
| iOS 26.4 及更高版本，以及大多数其他客户机 | 26.4 beta（`26.4-23E5207q`） |
| 运行 iOS 27.0 及更高版本的 iPhone17,3，27.0 的 beta 和 RC 除外 | 27.2（`27.2-24B115`） |
| 运行 27.2 及更高版本的 Apple Vision Pro 和 Apple Watch | 27.2（`27.2-24B115`） |
| 运行 watchOS 26（26.4 及更高版本）的 Apple Watch | 26.4（`26.4-23E244`） |
| HomePod 软件 26.5 | 26.5（`26.5-23F75`） |
| iPhone11,6 | 其自身版本的 cloudOS |

26.4 beta 是包含 `vphone600ap` 的最新 cloudOS，客户机的内核、SEP 和设备树都来自这一身份，而且除了 `vphone-cli` 之外不需要任何其他东西。有三种客户机需要改用 27.2：

- iOS 27 会写入 decmpfs `type 16`（LZ4）文件（例如 SplashBoard 快照），而 26.4 内核无法打开它们（`EIO`）。在 26.4 内核上创建的 iPhone17,3 必须重建才能读取这些文件。
- 运行 visionOS 27.2 的 Apple Vision Pro 在 cloudOS 26.4 上窗口没有画面。
- Apple Watch 只能启动用 watchOS kext 重新构建的内核，目前有 cloudOS 26.4（23E244）和 27.2 内核的配方。更高版本的 watchOS 使用同一主版本中最新的配方。

之后的所有 cloudOS 都只列出 PCC 主板和 `vresearch101ap`：`SupportedProductTypes` 中已没有 `iPhone99,11`，也没有 `kernelcache.*.vphone600`、`sep-firmware.vphone600` 或 `DeviceTree.vphone600ap`。在这类 cloudOS 上由研究主板代替（Research Board 补丁集）：

- `fw patch` 把研究主板的设备树和 SEP 转换为 vphone600 的版本，并按照该 kernelcache 的配方，用 vphone600 的虚拟化 kext 重新构建它的 kernelcache。
- KDK 提取和链接都以你的身份运行（`vphone-cli fw kernelcache`），链接使用构建该 kernelcache 时所用的 kmutil。见[kernelcache 配方](../../../VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes/README.md)和[固件准备](firmware-preparation.md)。
- 没有配方覆盖的 cloudOS 会被 `fw prepare` 拒绝。
- `fw catalog` 会在推荐的 cloudOS 旁列出 iPhone 版本自己的 cloudOS，即不高于该版本且有配方的最新 cloudOS，Launchpad 在 **Firmware**（固件）下提供它。

iOS 或 iPadOS 27 及更高版本的 Minimal 预设不能在 cloudOS 26 内核上使用：`fw prepare` 和 `fw patch` 会拒绝它。目录中有该版本自己的 cloudOS 时（iPhone，iOS 27.2 及更高版本），Launchpad 会使用它；没有时，New Machine 会提示只能使用 standard 预设。`vphone-cli vm create` 仍使用推荐的 cloudOS，有该版本自己的 cloudOS 时，拒绝信息会给出它。

| cloudOS | `vresearch101ap` | `vphone600ap` | kernelcache 配方 |
| --- | --- | --- | --- |
| `26.4-23E5207q` (beta) | 有 | 有 | 不需要 |
| `26.4-23E244` | 有 | 无 | 有 |
| `26.4.1-23E254` | 有 | 无 | 无 |
| `26.5-23F75` | 有 | 无 | 有 |
| `26.5.2-23F83` | 有 | 无 | 无 |
| `26.6-23G71` | 有 | 无 | 有 |
| `26.6.1-23G82` | 有 | 无 | 无 |
| `26.7-23H20` | 有 | 无 | 有 |
| `27.2-24B115` | 有 | 无 | 有 |

cloudOS 26.7 无法使用：上次尝试时，CFW 补丁 `_vm_fault_enter_prepare` 在它的内核中找不到补丁位置。它尚未启动过。

### iOS 18 客户机

iOS 18.1 到 18.7.2 运行在各自版本的 cloudOS 上，用户空间来自 iPhone XS 系列的 IPSW：

- 用 `vm create --device iPhone11,6` 创建。默认使用 Minimal 预设；`--preset standard` 已在 18.6 上验证。
- `fw catalog --device iPhone11,6` 会列出这些版本。
- 它们的内核是 kernel-first 布局，在任何 macOS 上都由 macOS 15 的 kmutil 链接（见[固件准备](firmware-preparation.md#链接组合的-kmutil)）。
- Launchpad 以 iPhone XS Max 的名义提供它们。

18.7.2 已在 3.x 上启动过。其他版本上次检查时使用的是 2.x。

### iPhone17,3 上的 iOS 27.3

iOS 27.3 把每一帧交给显示驱动时使用了更大的结构，而 cloudOS 27.2 的内核会拒绝它。`VPhone.bundle` 3.3.0 及更新版本会转换每一帧。如果虚拟机的客户机环境较旧，窗口会一直是黑的，直到你更新客户机环境；见[故障排查](../help/troubleshooting.md#ios-273-的虚拟机窗口一直是黑的)。

iOS 27.3.1 使用相同的结构，已在 3.4.6 上运行过。27.4 beta 应该可以正常显示，但尚未运行过。

watchOS、tvOS、visionOS、HomePod 软件和 HomeView 的 27.3.1 也使用这个结构。`VPhone.bundle` 3.4.6 及更新版本会转换它们的帧，`minimal` 预设也包括在内。Apple Watch 虚拟机和使用 `minimal` 的虚拟机需要重新创建才会生效：更新客户机环境不会改动它们的系统文件。

### cloudOS 27.2 上的 iPhone19 机型

如果客户机环境来自 `VPhone.bundle` 3.3.2 或更早版本，iPhone19 机型在 cloudOS 27.2 上会停在 Apple 标志，calaccessd 等系统服务反复崩溃。请用 3.3.3 或更新版本更新客户机环境；虚拟机的数据会保留。推荐的 cloudOS 26.4 beta 没有这个问题。

已用 iOS 27.2 上的 iPhone19,4 检查。其他 iPhone19 机型尚未在修复后运行过。

## 3.x 的测试结果

以下内容来自各版本的发布说明。3.3.3 和 3.4.0 的测试在搭载 M4 和 M1、运行 macOS 27.3.1 的 Mac 上进行；3.4.6 的测试在搭载 M4、运行 macOS 27.3.1 的 Mac 上进行。这几个版本都没有在 macOS 26 或更早版本上测试过。

| 客户机 | 版本 | 上次运行所用版本 |
| --- | --- | --- |
| iPhone17,3 | cloudOS 27.2 上的 iOS 27.3.1 | 3.4.6 |
| iPhone17,3 | iOS 26.6.2 | 3.4.6 |
| iPhone19,4（iPhone Duo） | iOS 27.3.1 | 3.4.6 |
| iPhone19,4（iPhone Duo） | cloudOS 27.2 上的 iOS 27.2 | 3.4.0 |
| iPhone19,4（iPhone Duo） | cloudOS 26.4 上的 iOS 27.1 | 3.3.3 |
| iPhone17,2 | iOS 26.5 | 3.3.3 |
| iPhone（未记录机型） | iOS 18.6.2、27.0.1 和 27.2 | 3.3.2 |
| iPad（iPad16,1） | iPadOS 27.3.1 | 3.4.6 |
| Apple TV 4K | tvOS 26.6 | 3.4.0 |
| Apple TV 4K（AppleTV14,1） | tvOS 27.3.1 | 3.4.6 |
| Apple TV HD（AppleTV5,3） | tvOS 26.6.1 | 3.4.6 |
| HomePod mini（AudioAccessory5,1） | HomePod 软件 27.3.1 | 3.4.6 |
| HomeView（HomeAccessory17,1） | 27.3.1，跳过了设置 | 3.4.6 |
| Apple Watch（Watch7,18） | cloudOS 27.2 上的 watchOS 27.3.1，运行到配对屏幕 | 3.4.6 |
| Apple Vision Pro | cloudOS 27.2 上的 visionOS 27.3.1 | 3.4.6 |

## 其他 iPhone 机型

iPhone17,3 以外的机型见[其他 iPhone 机型](iphone-models.md)。以下机型上次检查时[使用的是 2.x](../legacy/firmware-results.md#其他-iphone-机型)，搭配 cloudOS `26.4-23E5207q`，没有在 3.x 上运行的记录：

- iPhone18,1（iPhone 17 Pro），iOS 26.6.2
- iPhone18,2（iPhone 17 Pro Max），iOS 27.0.1
- iPhone19,2（iPhone 18 Pro），iOS 27.0.1

### iOS 27 上的 iPhone18,1 和 iPhone18,2

这两款需要 `kernel-boot-shared_region_size` 补丁（[issue #596](https://github.com/Lakr233/vphone-cli/issues/596)，27.0 和 27.0.1），`standard` 预设会在 iOS 27 基础系统上开启它。它们的 dyld 共享缓存大于 cloudOS 26.4 内核的共享区域，该补丁会扩大这个区域。

没有该补丁时，`cfw install` 会拒绝这样的缓存，而不是留下一个 launchd 以 `Library not loaded: /usr/lib/libSystem.B.dylib` panic 的客户机。请保持该补丁开启，或者用 iPhone17,3 运行 iOS 27，在这些设备上使用 iOS 26。

## iPadOS

iPad 客户机见 [iPadOS 客户机](ipados.md)。iPadOS 27.0.1 已在 3.4.0 上运行过，27.3.1 已在 3.4.6 上运行过。iPad16,1 搭配 iPadOS 26.6.2 和 cloudOS `26.4-23E5207q` 的组合，上次检查时[使用的是 2.x](../legacy/firmware-results.md#ipados)。

## Apple TV、HomePod 与 HomeView

tvOS 27.0（24J361）、tvOS 27.2 beta（24K120）、tvOS 27.3.1（24K330）和 HomeView 软件 27.2（24V514）的 OTA 使用 LZRAVEN 压缩负载，只有 macOS 27 能够解压。在较旧的 Mac 上，`fw catalog` 不会列出它们；如果指定其中任何一个，会在下载任何内容之前被拒绝。`AppleTV14,1` 在那里的默认版本是 tvOS 26.6。HomePod 软件以及 27.3 及更高版本的 HomeView 软件以 IPSW 提供，没有这项限制。

Apple TV 4K（第 4 代），即 `AppleTV18,1` / `J265AP`，目前仅供早期适配，使用 tvOS 27.2 beta 和 tvOS 27.3.1。它需要 macOS 27 和 `tvos-4k` 预设。上次检查时使用的是 2.x，当时启动到了语言屏幕，设置没有完成。见[适配记录](../../../Research/Firmware/tvos_support/apple-tv-4k.md)。

更早的系统版本，例如运行 27.0 的 HomePod mini 和运行 watchOS 26.4 的 Watch7,18，上次检查时[使用的是 2.x](../legacy/firmware-results.md#macos-2662-宿主机)。

全部补丁及各自的适用范围见[补丁清单](../../../Research/0_binary_patch_comparison.md)。

## 另请参阅

- [固件准备](firmware-preparation.md)
- [其他 iPhone 机型](iphone-models.md)
- [iPadOS 客户机](ipados.md)
- [创建与运行虚拟机](../machines/create-and-run.md)
- [旧版固件测试结果（已弃用）](../legacy/firmware-results.md)
