# 故障排查

找到你看到的症状或错误信息，然后按照其下方的方法处理。网络问题请参阅[网络](../networking/overview.md)。

## `host preflight` 失败，或虚拟机无法启动

vphone 只能在搭载 M2 或更新芯片、运行 macOS 15.2 或更新版本的实体 Mac 上运行。从你使用的 `VPhone.bundle` 中运行预检：

```sh
vphone-cli host preflight
```

它会指出缺少什么。`vphone-hv` 不会在搭载 M1 的 Mac 上启动，也无法在 macOS 虚拟机中运行。搭载 M1 的 Mac 请使用 2.x 版本，见[下载](../get-started/downloads.md#2x-版本)。如果 `vphone-hv` 缺少 `com.apple.security.hypervisor` 授权，说明 bundle 已损坏或被重新签名；请重新安装 bundle。

## `vm create` 打印了 vphoned 成功信息，但没有虚拟机在运行

这是正常的。创建流程会临时以图形界面启动一次，发送一次真实的 ping，并在返回前停止这次启动。要使用虚拟机，请启动它：

```sh
vphone-cli vm launch <name>
```

加上 `--detach` 可以在 vphoned 响应后立即拿回终端；虚拟机的输出会写入 `~/Library/Logs/vphone-launchpad/<name>.log`（位于 Host Setup 中所选库（而非默认的 `~/.vphone/machines` 或 `VPHONE_LIBRARY_ROOT`）的虚拟机使用 `<name>-<digest>.log`，该虚拟机较早的 `<name>.log` 会在 Launchpad 首次需要它时自动移到新名称）。如果虚拟机退出、panic 或在 `--timeout` 内没有响应，命令会以 1 退出；发生 panic 或超时的虚拟机会一直运行，直到 `vphone-cli vm stop <name>`。

## 停在“Press home to continue”

点击虚拟机窗口标题栏中的主屏幕按钮。当前的 JB 流程不会安装 VNC 服务器。

## App 因 `EXC_GUARD` / `GUARD_TYPE_MACH_PORT` 退出

内核补丁 `kernel-boot-thread_guard_violation` 会阻止致命的 Mach 端口守卫投递。它只适用于 iOS 16、17 或 18 基础系统；iOS 18 基础系统需要它才能启动，所有预设都会在这类系统上开启它。其他基础系统无法选择这个补丁，因此在 26.x 基础系统上触发这个守卫的 App 仍会退出。见 [issue #291](https://github.com/Lakr233/vphone-cli/issues/291)。

## iOS 27.3 的虚拟机窗口一直是黑的

`VPhone.bundle` 3.2.2 及更早版本无法显示 cloudOS 27.2（默认组合）上的 iOS 27.3。客户机在正常运行，它的截图里也有画面。3.3.0 修复了这个问题。已有的虚拟机会保留数据，不需要重新创建。更新大约需要 30 秒和 10 GB 可用磁盘空间。

在 Launchpad 中，[把虚拟机迁移到新版本](../get-started/downloads.md#把虚拟机迁移到新系列)，并保持 **Update guest environment**（更新客户机环境）打开。如果虚拟机已经在使用新版本，请停止它，然后在菜单中选择 **Update Guest Environment**（更新客户机环境）。

在终端中，使用新 bundle 里的 `vphone-cli`：

```sh
vphone-cli vm stop myphone
vphone-cli cfw update-environment myphone
vphone-cli vm launch myphone
```

## Mac 的键盘在客户机中没有反应

`VPhone.bundle` 3.0 到 3.2.2 会丢失所有按键。请按上面的方法把已有的虚拟机更新到 3.3.0。如果键盘仍然没有反应，请确认 **设备 > 使用硬件键盘** 已打开。

## 恢复或首次启动失败

- 在手动流程中，让虚拟机保持在 DFU 模式，直到 `restore` 退出。
- 确认在线票据请求能够访问 Apple。
- 对于完整流程，请用一个**新名称**并加上 `-v` 重新运行 `vm create`，以获取工具的详细输出。
- 内存或磁盘紧张时，避免同时创建多台虚拟机。
- 把 iPhone IPSW 与 PCC 映像组合使用之前，请查看[固件兼容性](../firmware/compatibility.md)。

## 客户机已启动，但 vphoned 在创建期间没有响应

首次启动检查会在 300 秒后超时。创建流程使用图形界面启动，因为新恢复的客户机在首次无界面启动时可能不会启动 vphoned。成功标记能证明什么，请参阅[创建与运行](../machines/create-and-run.md)。

## `Mounting the guest volume … did not finish`

创建虚拟机、`cfw install` 和 `cfw update-environment` 会从磁盘映像挂载客户机的卷。macOS 把这个映像当作可移除的宗卷；如果这台 Mac 还没有允许 VPhone 访问可移除的宗卷，macOS 会弹出隐私授权窗口，并在有人回应之前一直挂起这次挂载。挂载超过 120 秒仍未完成时，vphone 会停止它并报告这个错误。请在弹窗中允许 VPhone，或在“系统设置 > 隐私与安全性 > 文件与文件夹”中为 VPhone 打开“可移除的宗卷”，然后重新运行命令。如果这台 Mac 只能远程访问，请先在它的屏幕前或通过屏幕共享授权一次，再无人值守地运行这些命令。

## Xcode 或 Instruments 把客户机列为离线

如果客户机根本没有列出，需要先接入它；见 [Xcode 与访达](../machines/xcode-and-finder.md)。

CoreDevice 把客户机配对为有线设备，但只在有程序占用隧道时才让它保持连接。没有隧道时，`xcrun xctrace list devices` 会把客户机列在“Devices Offline”下，`xctrace record --device <UDID>` 会等待设备启动，约 30 秒后放弃。Instruments 只会提出连接网络设备，不会连接有线设备。

让 `vphone-hv` 在客户机运行期间保持隧道开启：

- 在虚拟机窗口中选择 **Diagnostics > Keep Developer Tunnel Open**。设置立即生效，并保存到这台虚拟机。
- 或者在终端中运行：

  ```sh
  vphone-cli vm config <name> --developer-tunnel on
  ```

  这会从下次启动起生效。`vm info` 会以 `developer tunnel` 显示这项设置。

vphoned 响应后，`vphone-hv` 会针对客户机运行 `/usr/bin/devicectl`，并在该进程每次退出时重新启动它。如果 Mac 上没有 `/usr/bin/devicectl`，虚拟机日志会显示一行 `[developer-tunnel]`，且不会保持隧道开启。

不支持这项设置的 bundle 可以改在终端中保持隧道。从 `vphone-cli vm info <name>` 取得客户机的 UDID，然后让下面的命令一直运行：

```sh
/usr/bin/devicectl device notification observe --device <UDID> \
  --name com.vphone.keepalive --session-timeout 3500 --timeout 3600
```

`--session-timeout` 必须小于 `--timeout`。命令会在一小时后退出，届时再运行一次。

隧道建立后的一分钟左右，`xctrace record --attach` 可能因 `Cannot find process matching name` 或 `Cannot find process for provided pid` 失败。稍等片刻再试。

## 另请参阅

- [宿主机设置](../get-started/host-setup.md)
- [创建与运行](../machines/create-and-run.md)
- [固件兼容性](../firmware/compatibility.md)
