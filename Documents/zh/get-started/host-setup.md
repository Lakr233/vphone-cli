# 宿主机设置

确认你的 Mac 能否运行 vphone。从 3.0 起，vphone 使用 `vphone-hv` 运行客户机。它基于 Apple 公开的 `Hypervisor.framework`，因此系统完整性保护（SIP）可以保持完全启用。

## 系统要求

- 一台搭载 M3 或更新芯片的 Apple Silicon Mac。vphone 已在 M3、M4、M5 和 M6 上验证。M1 和 M2 未经测试。
- macOS 15.2 或更新版本。
- 一台实体 Mac。`vphone-hv` 无法在 macOS 虚拟机中运行。

无需更改任何宿主机安全设置：不用进入 macOS 恢复环境，不用运行 `csrutil`，不用设置 boot-args，也不用配置 AMFI 允许列表。Research Guests（研究客户机）可以保持关闭。

## 默认后端

`vphone-hv` 位于 `VPhone.bundle/Contents/MacOS` 中，仅携带公开的 `com.apple.security.hypervisor` 授权。以下操作默认使用它（`--backend hypervisor`）：

- `vphone-cli vm create` 和 `vphone-cli vm launch`
- DFU 恢复：先运行 `vphone-cli vm launch --dfu`，再运行 `vphone-cli restore`
- 模板设置
- Launchpad 中的 **New Machine**

检查它能否在这台 Mac 上启动：

```sh
vphone-cli host preflight
```

如果这台 Mac 本身是虚拟机，或者 `vphone-hv` 缺少授权，预检会失败。

## 管理员密码

用 IPSW 创建虚拟机时会请求一次管理员密码，因为 `cfw install` 需要以 root 身份挂载客户机磁盘。Launchpad 通过它的辅助程序完成这一步。从现有模板克隆虚拟机不需要 root。这两种情况都与 SIP 无关。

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

## PV=3 后端

PV=3 后端 `vphone-vm` 使用 Apple 私有的 `Virtualization.framework` 授权。只有这个后端需要在 macOS 恢复环境中放宽 SIP、启用 Research Guests，并配置 `vphone-escalator` 允许列表。为单台虚拟机切换后端：

```sh
vphone-cli vm config myphone --backend pv3        # 使用 vphone-vm
vphone-cli vm config myphone --backend hypervisor # 切回 vphone-hv
```

请先按照[旧版宿主机设置（放宽 SIP / PV=3，已归档）](legacy-sip-host-setup.md)设置宿主机。

## 另请参阅

- [旧版宿主机设置（放宽 SIP / PV=3，已归档）](legacy-sip-host-setup.md)
- [快速开始](quick-start.md)
- [创建与运行虚拟机](../machines/create-and-run.md)
- [故障排查](../help/troubleshooting.md)
