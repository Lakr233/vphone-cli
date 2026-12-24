# 旧版固件测试结果（已弃用）

用 2.x 或更早版本的 bundle 得到的固件测试结果，仅作为历史记录保留。当前版本请参阅[固件兼容性](../firmware/compatibility.md)。这里的结果不代表该组合可以在 3.x 上使用。

[已测试的环境](../firmware/compatibility.md#已测试的环境)下的表格也包含 3.0 之前的结果，即没有日期以及日期早于 2026-12-19 的行。

## macOS 26.6.2 宿主机

于 2026-10-23 使用 bundle 2.12.1、2026-10-24 使用 2.12.2 检查，宿主机为 Mac mini M4（Mac16,10，16 GB，macOS 26.6.2 25G83）。每台虚拟机都通过 CLI 全新创建，并以无界面方式启动两次：vphoned 有响应，`device.info` 报告了正确的版本，串口日志中没有 panic。“默认”表示当时 `fw catalog` 在这台 Mac 上为该设备给出的最新组合。

| 客户机 | 固件 | cloudOS | 结果 |
| --- | --- | --- | --- |
| iPhone17,3 | iOS 27.0.1（默认） | `26.4-23E5207q` | 构建模板、克隆、两次启动 |
| iPhone18,2 | iOS 27.0.1（默认） | `26.4-23E5207q` | 构建模板、克隆、两次启动 |
| iPad16,1 | iPadOS 27.0.1（默认） | `26.4-23E5207q` | 构建模板、克隆、两次启动 |
| iPhone17,3 | iOS 26.6.2 | `26.4-23E5207q` | 构建模板、克隆、两次启动 |
| iPhone17,3 | iOS 26.6.2 | `26.6-23G71` | 研究主板：原生 KDK 提取，macOS 26 链接后无残留 auth stub，28 个 kernelcache 补丁，两次启动 |
| iPhone17,3 | iOS 26.5 | `26.5-23F75` | 研究主板，同上 |
| iPhone17,3 | iOS 26.4 | `26.4-23E244` | 研究主板，同上 |
| iPhone17,3 | iOS 18.6.2 | `26.1-23B85` | 构建模板、克隆、两次启动 |
| iPhone11,6 | iOS 18.7.2（默认） | `18.7.2-22H43` | Minimal，组合通过 ssh 由 macOS 15.7.7 虚拟机的 kmutil 链接，两次启动 |
| iPhone11,6 | iOS 18.6 | `18.6-22G86` | 同上：该配方的首次启动 |
| iPhone11,6 | iOS 18.7 | `18.7-22H20` | 同上：该配方的首次启动 |
| Watch7,18 | watchOS 26.4（默认） | `26.4-23E244` | `watchos` 预设，手表 kernelcache 组合，两次启动 |
| AppleTV5,3 | tvOS 26.6（默认） | `26.4-23E5207q` | `tvos` 预设，两次启动 |
| AppleTV14,1 | tvOS 26.6（macOS 26 上的默认） | `26.4-23E5207q` | `tvos-4k` 预设，26.6 OTA 用户空间，两次启动 |
| AudioAccessory5,1 | HomePod 软件 27.0（macOS 26 上的默认） | `26.4-23E5207q` | `homepod-mini` 预设，两次启动 |

tvOS 27.0（AppleTV14,1）和 HomePod 软件 27.2（AudioAccessory5,1）需要 macOS 27，因此在下载任何内容之前就被拒绝。

那个时期还有两项结果：

- **Apple TV 4K（第 4 代）**，cloudOS `26.4-23E5207q` 上的 tvOS 27.2 beta（`24K120`），2026-10-24：完成了恢复和自定义固件安装，并两次冷启动到 vphoned 和旧版 TVSetup 的 4K 语言屏幕。设置没有完成。
- **cloudOS 26.7（23H20）**，使用 iOS 26.6.2 的用户空间：它的组合可以链接，28 个 kernelcache 补丁也都已应用，但 CFW 补丁 `_vm_fault_enter_prepare` 在该内核中找不到补丁位置。它没有启动。

## iOS 18 客户机

iPhone11,6 的全部七个组合（18.1 到 18.7.2，各自使用其版本的 cloudOS）都使用 Minimal 预设和 2.17.1 构建启动到了 vphoned（2026-11-13 和 14 日）。见[cryptex 记录](../../../Research/Firmware/trusted_darwinos_cryptexes.md)。

## 其他 iPhone 机型

| 宿主机 | iPhone 恢复 IPSW | PCC/cloudOS IPSW | 观察结果 |
| --- | --- | --- | --- |
| Mac17,9 (M5 Pro) 27.0.1 | `18,1_26.6.2_23G90` (iPhone 17 Pro) | `26.4-23E5207q` | Launchpad `vm create`（2.5.1 本地 bundle）：准备、补丁、恢复、CFW、启动到主屏幕，402x874 pt @3x，`model` 为 iPhone18,1，vphoned ping |
| Mac17,9 (M5 Pro) 27.0.1 | `18,2_27.0.1_24A446` (iPhone 17 Pro Max) | `26.4-23E5207q` | 打上 `kernel-boot-shared_region_size` 补丁后**可以启动**（2026-10-06，bundle 2.6.0-local.0d5e6f90）：`dyld cache mapped system-wide`，0 次 panic，vphoned 报告版本为 27.0.1，主屏幕为 440x956 pt @3x |
| Mac17,7 (M5 Max) 26.4 | `19,2_27.0.1_24A446` (iPhone 18 Pro) | `26.4-23E5207q` | 集成 ARM64E_X1 兼容后**可以启动**（2026-10-17）：离线恢复无错误，根卷封印验证通过，vphoned ping，“设置”、Safari 浏览器和“计算器”均可打开 |

iPhone18,2 在 27.0.1 上的 dyld 共享缓存记录的 `sharedRegionSize` 为 `0x185804000`，大于 cloudOS 26.4 内核的 `0x180000000` 共享区域；iPhone17,3 的缓存（`0x17D508000`）放得下。`kernel-boot-shared_region_size` 补丁把该区域扩大到 `0x1C0000000`，这是不超过该内核自身任务映射上限的最大值。

## iPadOS

| 宿主机 | iPad 恢复 IPSW | PCC/cloudOS IPSW | 观察结果 |
| --- | --- | --- | --- |
| Mac17,9 (M5 Pro) 27.0.1 | `iPad16,1,iPad16,2_26.6.2_23G90` | `26.4-23E5207q` | 准备、补丁、恢复、CFW（2.2.5 辅助程序）、启动到 iPadOS 主屏幕，744x1133 pt @2x，`model` 为 iPad16,1，vphoned ping |
| Mac17,9 (M5 Pro) 27.0.1 | `iPad16,1,iPad16,2_27.0.1_24A446` | `26.4-23E5207q` | 从目录用 Launchpad 运行 `vm create --device iPad16,1`（2.4.0 bundle）：准备、补丁、恢复、CFW、启动到 iPadOS 主屏幕，744x1133 pt @2x，`model` 为 iPad16,1，`ios_version` 为 27.0.1，vphoned ping |

## iOS 27.0.1 上的 iPhone17,3

iOS 27.0.1（24A446）在 bundle 2.5.0 及更早版本上首次启动失败：TXM 的 selector-24 预检查在 init 阶段拒绝所有二进制文件，启动时以 `unexpected SIGKILL of init` panic。bundle 2.6.0 是第一个包含修复的版本，即 `txm-boot-precheck_admission` 补丁，它在 `26.4-23E5207q` 上把 27.0.1 启动到了 vphoned（2026-10-04）。见[研究记录](../../../Research/Firmware/txm_selector24_cms_gate.md)。

后来 `txm-cfw-executable_remap` 取代了该补丁。见[替换方案评估](../../../Research/Firmware/txm_executable_remap.md)。

## 早期报告的组合

以前的 README 记录了以下组合。它们早于单一模式流程，或者缺少同等的 vphoned 证据。

| 宿主机          | iPhone                | CloudOS         |
| --------------- | --------------------- | --------------- |
| Mac16,11 27.0b2 | `17,3_18.6.2_22G100`  | `26.1-23B85`    |
| Mac16,8 26.5.1  | `17,3_26.0_23A341`    | `26.1-23B85`    |
| Mac16,8 26.5.1  | `17,3_26.0.1_23A355`  | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.1_23B85`     | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.3_23D127`    | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.3_23D127`    | `26.3-23D128`   |
| Mac16,12 26.3   | `17,3_26.3.1_23D8133` | `26.3-23D128`   |
| Mac16,11 26.2   | `17,3_26.4_23E246`    | `26.4-23E5207q` |
| Mac16,11 26.2   | `17,3_26.5_23F77`     | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_26.5.2_23F84`   | `26.4-23E5207q` |
| Mac16,6 26.4.1  | `17,3_26.6_23G71`     | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_26.6.1_23G83`   | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_26.6.2_23G90`   | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5380h`  | `26.4-23E5207q` |
| Mac16,6 26.4.1  | `17,3_27.0_24A5390f`  | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_27.0_24A5408d`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5418b`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5424a`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5430a`  | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_27.0_24A435`    | `26.4-23E5207q` |

## 另请参阅

- [旧版本（已弃用）](versions.md)
- [固件兼容性](../firmware/compatibility.md)
