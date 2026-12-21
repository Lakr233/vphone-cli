# 宿主机设置

确认你的 Mac 能否运行 vphone。vphone 使用 `vphone-hv` 运行客户机。它基于 Apple 公开的 `Hypervisor.framework`，因此系统完整性保护（SIP）可以保持完全启用。

## 系统要求

- 一台搭载 M2 或更新芯片的 Apple Silicon Mac。vphone 已在 M2、M3、M4、M5 和 M6 上验证。
- macOS 15.2 或更新版本。
- 一台实体 Mac。`vphone-hv` 无法在 macOS 虚拟机中运行。

无需更改任何宿主机安全设置：不用进入 macOS 恢复环境，不用运行 `csrutil`，也不用设置 boot-args。

## 搭载 M1 的 Mac

vphone 3.x 不会在 M1 上启动，它尚未在 M1 上测试过。这些 Mac 请继续使用 2.x 版本。2.x 版本仍可下载，请参阅[下载](downloads.md#2x-版本)。它们需要放宽 SIP，具体见 [2.21 手册中的宿主机设置](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/zh/get-started/host-setup.md)。

## 检查这台 Mac

`vphone-hv` 位于 `VPhone.bundle/Contents/MacOS` 中，仅携带公开的 `com.apple.security.hypervisor` 授权。每台虚拟机都运行在它上面：`vm create`、`vm launch`、DFU 恢复、模板设置，以及 Launchpad 中的 **New Machine**。

检查它能否在这台 Mac 上启动：

```sh
vphone-cli host preflight
```

如果这台 Mac 搭载 M1 芯片、运行的 macOS 早于 15.2、它本身是虚拟机，或者 `vphone-hv` 缺少授权，预检会失败。

## 管理员密码

`vphone-cli` 以你的身份创建、更新和运行虚拟机，不需要 `sudo`。Launchpad 会请求一次管理员密码，用于安装以 root 身份运行 `cfw install` 及其他固件步骤的辅助程序。

## 单独构建 vphone-hv

`VPhoneHypervisor` 也可以在 Xcode 工作区之外单独构建，只需要 Xcode Command Line Tools（`xcode-select --install`）：

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

列出的授权只有一项：

```xml
com.apple.security.hypervisor = true
```

如何用准备好的固件直接运行单独构建的程序，请参阅 [`VPhoneHypervisor` 说明](../../../VPhoneHypervisor/README.md)。测试矩阵见 [Full-SIP 验证报告](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md)。

## 另请参阅

- [快速开始](quick-start.md)
- [下载](downloads.md)
- [创建与运行虚拟机](../machines/create-and-run.md)
- [故障排查](../help/troubleshooting.md)
