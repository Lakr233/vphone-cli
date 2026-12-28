# 宿主机设置

确认你的 Mac 能否运行 vphone。无需更改任何宿主机安全设置：系统完整性保护（SIP）保持完全启用，不用进入 macOS 恢复环境，不用运行 `csrutil`，也不用设置 boot-args。

## 系统要求

- 一台 Apple Silicon Mac。vphone 已在 M1、M2、M3、M4、M5 和 M6 上验证。
- macOS 26 或更新版本（已测试与支持；旧版本 macOS 上的错误不予受理）。
- 一台实体 Mac。`vphone-hv` 无法在 macOS 虚拟机中运行。

## 搭载 M1 的 Mac

M1 需要 vphone 3.3.0 或更新版本，更早的 3.x 版本会拒绝在 M1 上启动。

建议使用 16 GB 内存。在只有 8 GB 内存的 Mac 上，请给虚拟机分配 4 GB（`--memory 4096`），并且一次只运行一台；高负载时 iOS 可能会结束 App。

## 检查这台 Mac

每台虚拟机都在 `vphone-hv` 中运行。它位于 `VPhone.bundle/Contents/MacOS` 中，仅携带公开的 `com.apple.security.hypervisor` 授权。检查它能否在这台 Mac 上启动：

```sh
vphone-cli host preflight
```

如果这台 Mac 运行的 macOS 早于 15.2、它本身是虚拟机，或者 `vphone-hv` 缺少授权，预检会失败；在低于 macOS 26 的不受支持版本上会输出警告。Launchpad 在低于 macOS 26 的系统上每次启动时也会弹窗提示。

## 管理员密码

`vphone-cli` 以你的身份创建、更新和运行虚拟机，不需要 `sudo`。如果希望完全不出现管理员密码或触控 ID 提示，请下载 `VPhone.bundle` 并自行运行 `VPhone.bundle/Contents/MacOS/vphone-cli`（参阅[创建与运行虚拟机](../machines/create-and-run.md)）。

Launchpad 在安装特权辅助程序和授权特权操作时，会请求管理员密码或触控 ID。原因如下：

- 由 Launchpad 启动的客户机使用 Launchpad 的麦克风、相机和定位权限。因此 Launchpad 把 Core Bundle 存放在 root 所有的文件夹 `/Library/Application Support/vphone-launchpad/Bundles` 中，这样以你的身份运行的其他程序就无法替换 bundle 并借用这些权限。
- 如果改为检查 Developer ID 签名，就需要经过公证的 `VPhone.bundle`。该 bundle 包含修改固件与系统组件的代码，可能被杀毒软件误报，因此它保持 ad hoc 签名。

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
