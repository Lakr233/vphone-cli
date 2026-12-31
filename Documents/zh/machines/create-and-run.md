# 创建与运行虚拟机

在终端中用 `vphone-cli` 创建、启动和停止虚拟机。不使用 Launchpad、用脚本创建虚拟机，或者需要重复执行流程中的某个阶段时，请参阅本页。

虚拟机保存在 `~/.vphone/`。运行 `vphone-cli <group> --help` 查看全部命令。

## 创建虚拟机

你需要一个 iPhone17,3 恢复 IPSW 和一个兼容的 PCC/cloudOS IPSW，可以是本地路径或 URL。[兼容性](../firmware/compatibility.md)列出了目前已验证的组合。

```sh
vphone-cli host preflight
vphone-cli vm create myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
```

创建过程依次经过以下阶段：准备、固件补丁、在线 DFU 恢复、在宿主机上装载并安装 CFW、首次图形界面启动。

- 需要联网获取恢复票据。
- `vm create` 以你的身份运行，不需要 `sudo`。它不以 root 挂载客户机磁盘，卸载磁盘后再把客户机文件的所有者和权限写回磁盘映像。
- 默认虚拟磁盘为 64 GB。

成功时会以 `[+] First boot: vphoned ping succeeded.` 和 `CFW VM created; vphoned connected. Guest user environment is untouched.` 结束。之后虚拟机会停止。

### 选项

| 选项 | 作用 |
| --- | --- |
| `--iphone-version`、`--iphone-build` | 像 `fw prepare` 一样为 `--device`（默认为 iPhone17,3）解析 iPhone IPSW，而不必传入 `--iphone-source`。 |
| 省略 `--cloudos-source` | 使用目录为该版本推荐的 cloudOS，即 `fw catalog` 列出的那个。 |
| `--disk-size` | 虚拟磁盘大小，单位为 GB（默认 64）。 |
| `--preset` | 补丁预设名称，或预设 plist 的路径（默认 `standard`）。运行 `fw patches` 查看每个预设应用哪些补丁。 |
| `--cpu` | CPU 核心数（默认 8）。 |
| `--memory` | 内存，单位为 MB（默认 8192）。 |
| `--network` | `nat`（默认）、`tunnel` 或 `none`。 |
| `--unlock-at-startup` | `on` 或 `off`（默认）。 |
| `--no-template` | 单独构建虚拟机，不从模板克隆。 |
| `--skip-first-boot` | 跳过最后的启动，适用于由调用方自行启动虚拟机的情况。 |
| `--bootstrap roothide` | 在首次启动时安装软件包环境。见[软件包环境](package-environment.md)。 |
| `--krw` | 让客户机中的程序读写内核内存，供研究使用。仅支持 iPhone 和 iPad。见[内核读写](#内核读写)。 |
| `--keep-artifacts` | 保留体积很大的已准备恢复目录。磁盘空间紧张时不要加。 |

`--cpu`、`--memory`、`--network` 和 `--unlock-at-startup` 会为新虚拟机设置与 `vm config` 相同的配置项。

### 模板

默认情况下，流程会先构建一个[模板](../storage/templates.md)，再从模板克隆出虚拟机。之后用相同选项运行 `vm create` 时，会直接从该模板克隆，不再重新恢复。

### 补丁与固件准备

固件流程只有一种模式。它为启动链和客户机系统打补丁，安装 vphoned，用户环境保持为空：不会安装 Sileo、apt、TrollStore、SSH 服务器或 VNC 服务器。补丁预设决定应用哪些补丁；`vphone-cli fw set-patches` 配合 `--block` 或 `--allow` 可以单独关闭或开启某个补丁。

打补丁之前，创建流程会先准备固件：一次临时的 cloudOS 恢复用于提供 GPU 驱动，不含 vphone600 组件的 cloudOS 需要重新构建 kernelcache。见[固件准备](../firmware/firmware-preparation.md)。要从一份列表创建多台虚拟机，请参阅[批量创建虚拟机](../storage/many-machines.md)。

### 内核读写

`vm create --krw` 用于安全研究。它把 [libvmapplekrw](https://github.com/owngoal-dev/libvmapplekrw) 链接进客户机的内核，并安装它的命令和一个 libkrw 插件：

```sh
vmapplekrw info                    # 内核的位置及其 slide
vmapplekrw kr64 <address>          # 读取 64 位
vmapplekrw kw64 <address> <value>  # 写入 64 位
```

它代表一个已被攻击者控制的内核，不会关闭内核的任何保护。写入受保护的页会让客户机发生内核崩溃，与真机一致；访问未映射的地址也是如此。

- 可与 `standard`、`experimental` 和 `minimal` 预设一起使用，并支持 `fw catalog` 为 iPhone 或 iPad 提供的每个 cloudOS。
- 内核必须用 Apple 当初所用的工具重新链接。如果 Mac 上没有这些工具，首次使用时会下载约 1 GB。
- 带 `--krw` 的虚拟机不会从未启用它的模板克隆，反之亦然。
- 客户机中的其他程序也能使用它。不要在这样的虚拟机中存放私人数据。
- 在 Launchpad 中创建 iPhone 或 iPad 虚拟机时，可在 **新建虚拟机 > 高级选项 > 补丁 > 预设选项** 中开启 **Kernel read and write (libvmapplekrw)**。

要把它加到已有的虚拟机，请先停止虚拟机，然后运行：

```sh
vphone-cli fw set-patches myphone --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools
vphone-cli cfw update-kernel myphone
vphone-cli cfw update-environment myphone
```

`fw set-patches` 会替换该虚拟机之前的 `--allow` 和 `--block` 选择，因此请重复写上要保留的项。使用 `minimal` 预设的虚拟机无法这样修改，请新建一台。

## 启动与停止

```sh
vphone-cli vm launch myphone  # start the VM window and keep it running
vphone-cli vm launch myphone --detach  # start it in its own session and return once vphoned answers
vphone-cli vm stop myphone    # run from another terminal to stop it
```

不带选项的 `vm launch` 不等待 vphoned。虚拟机窗口和菜单提供主屏幕键和电源键、App 安装和文件浏览。`vm launch --headless` 启动时不显示虚拟机窗口和菜单栏。

`vm launch --enable-feature phyrw`（以及 `boot --enable-feature phyrw`）仅为本次启动开启按需启用的 `HVC #0` 物理内存接口（`libvmapplephyrw`）：允许客户机读写全部物理内存与已挂载 MMIO 寄存器并查询内核布局元数据，绕过客户机页表、PPL、SPTM 和 KTRR。该功能默认关闭，绝不写入 `config.plist` 或补丁清单，且不可与 `--dfu` 同用。客户机工具可通过 `make -C VPhoneGuestComponents libvmapplephyrw` 按需构建。

在 Launchpad 中，可在已停止虚拟机详情页的 **通用 > 高级** 分组中于启动前开启 **物理内存访问** 开关（仅对本次启动生效，需要支持 `--enable-feature` 的核心 Bundle，且不会写入 `config.plist`）；开启后仍需自行编译 `vmapplephyrw` 并拷入客户机中运行。

要在屏幕四周显示 iPhone、iPad 或 Apple Watch 的机身，请选择 **设备 > 显示 > 显示设备边框**。机身的圆角会像真机一样裁掉屏幕的四个角。除旧款 iPhone 的静音开关外，机身上的按钮都可以使用：用鼠标按住的时间，就是按住真机按钮的时间。拖动机身可以移动窗口。

要在客户机中输入，请点击虚拟机窗口，然后使用 Mac 的键盘。按下第一个键后，客户机会隐藏屏幕键盘，与连接了键盘的 iPhone 一样；选择 **设备 > 输入 > 切换软件键盘** 可以重新显示。如果不想让客户机使用 Mac 的键盘，请关闭 **设备 > 输入 > 使用硬件键盘**，然后重新启动虚拟机。

`vm launch --detach [--timeout <seconds>]` 会在独立的会话中启动虚拟机，因此关闭终端不会停止它，并会等待 vphoned。它会打印 `pid <n>` 和 `log <path>`，把虚拟机的输出追加到 `~/Library/Logs/vphone-launchpad/<name>.log`（非默认库使用 `<name>-<digest>.log`；该文件在每次启动时都会被截断，也就是 `vphone-launchpad-cli vm log <name>` 读取的文件），随后打印 `vphoned answered after <n>s` 并以 0 退出。如果虚拟机先退出，或日志显示内核 panic，或在 vphoned 响应之前超过 `--timeout`（默认 300），它会以 1 退出。panic 或超时会让虚拟机继续运行；请用 `vphone-cli vm stop <name>` 停止它。已在使用中的虚拟机会被拒绝并以 1 退出，而且 `--detach` 不能与 `--dfu` 一起使用。

iPhone Duo 客户机可以连接外接显示器：选择 **设备 > 显示 > 外接显示器**。外接显示器会显示客户机的屏幕，或 App 专门为外接显示器提供的内容。用 iOS 27 SDK 构建的 App 必须用 `UISceneAccessory` 注册这类内容；在 iOS 27.2 的测试中，即使注册过，也经常只显示镜像。

以下操作都会正常关闭客户机（vphoned `system.shutdown`）：

- 关闭虚拟机窗口
- ⌘Q
- `vm stop`
- 在运行 `vm launch` 的终端中按 Control-C

客户机停止后虚拟机即结束；如果 15 秒后仍未停止，也会结束。vphoned 无法代为响应的客户机（例如处于 DFU 或仍在启动中）会像拔掉电源一样立即关闭。再按一次 Control-C 会直接关闭，不再等待。

`vm stop` 只会结束虚拟机自己的进程 `vphone-hv`。其他打开了磁盘的程序（例如正在计算磁盘大小的 Launchpad、聚焦或备份工具）会被列出名称，但不会被终止。随后 `vm stop` 会等待约 3 秒，让虚拟机的文件、控制套接字和启动锁得到释放。全部释放后，它输出 `stopped` 并以 0 退出；否则在标准错误中列出仍被占用的内容，并以 1 退出。

## SSH Ramdisk

将已停止的虚拟机启动到独立的 SSH Ramdisk（`rd=md0`），同时保留持久化虚拟磁盘与 SEP，以便在 iOS 未运行时查看或修改 System（`/mnt1`）、Data（`/mnt2`）、Preboot（`/mnt6`）和 xART（`/mnt7`）：

```sh
vphone-cli vm launch myphone --ramdisk [--ipsw /path/to/Restore.ipsw] [--ssh-port <port>] [--headless] [--detach]
```

- Ramdisk 镜像按需从 `~/.vphone/ipsws` 中匹配的本地 IPSW（或 `--ipsw` 指定的路径）提取，并缓存在 `~/.vphone/ramdisks/` 下。
- 不带 `--headless` 时，`vphone-hv` 会打开内置终端窗口并自动连接到 Ramdisk；带 `--detach` 时，`vm launch` 会等待 SSH 响应并输出连接命令。
- 在 Launchpad 中可通过 **进入 SSH Ramdisk**（`⇧⌘↩`）执行同样流程：本地缺少对应 IPSW 时会弹出文件选择器，就绪后自动打开内置 SSH 终端。
- 认证默认使用自动生成的 Ed25519 密钥 `~/.vphone/ssh/id_ed25519`（同时注入 `~/.ssh/id_*.pub`），也支持使用备用密码 `alpine`。
- 进入 Ramdisk 终端后，运行 `mount_filesystems` 挂载 `/mnt1`、`/mnt2`、`/mnt6`、`/mnt7`，使用 `snaputil -l /mnt1` 查看 APFS 快照，停止虚拟机前运行 `unmount_filesystems`。通过回环转发端口同时支持 `scp` 与 `sftp`。

## 控制套接字

每台运行中的虚拟机在其文件夹中都有一个控制套接字 `vphone.sock`（`~/.vphone/machines/<name>/vphone.sock`）：输入一行 JSON，返回一行 JSON。多个连接可以同时处理；没有窗口的虚拟机也有这个套接字，此时 `tap` 和 `swipe` 通过 vphoned 的触摸注入实现，屏幕图像来自客户机。

除了 `tap`、`swipe`、`key` 和 `screenshot`，`rpc` 请求可以调用 [API 参考](../../../Research/vphoned_http_api.md)中的任何 vphoned 方法：

```sh
printf '%s\n' '{"t":"rpc","method":"device.info","params":{}}' | nc -U ~/.vphone/machines/myphone/vphone.sock
```

例如，`input.key` 配合 `{"name":"cmd+v"}` 可以粘贴，`input.type` 可以输入文本。需要 HTTP 和 WebSocket 访问时，请参阅[自动化 API](automation-api.md)。要存储客户机的内存，请发送 `memory.dump`，参阅[内存转储](memory-dumps.md)。

要向 App 发送内存警告，请在运行 iOS 18 或更高版本、带有内存警告补丁的客户机中打开一个 UIKit App，然后选择**诊断 > 模拟内存警告**。在脚本中，请等到 App 可以响应，再使用 `vphone-cli vm memory-warning myphone --json`，或通过 `vphone.sock` 发送 `memory.warning`；回复会给出处理警告的 App 名称。此操作不会增加内存压力，也不会模拟 jetsam。已在 iOS 27.2 上验证。

## 暂停与继续

暂停会让客户机停在当前状态：它的 App、时钟和网络连接都会等到你让它继续运行，在此期间 Mac 的处理器不被占用。客户机会保留内存，但仅限于虚拟机运行期间；暂停状态不会被存储。

- 在虚拟机窗口中选择 **Device > Pause Guest**，选择 **Device > Resume Guest** 可继续运行。
- 在终端中：`vphone-cli vm pause myphone` 和 `vphone-cli vm resume myphone`。
- 通过[控制套接字](#控制套接字)：`{"t":"pause"}` 和 `{"t":"resume"}`。

客户机暂停期间：

- 显示画面变暗，窗口副标题显示“已暂停”。轻点、按键和指针都不会传给客户机，因此继续运行时不会有迟到的输入。
- 需要 vphoned 的请求（例如 `rpc`、`screenshot` 或 `push`）会失败，并说明客户机已暂停。
- 暂停时已在进行的请求（例如文件 `push`）会等待客户机。如果暂停超过两分钟，它会失败；请在恢复后重新发送。
- 仍然可以存储[内存转储](memory-dumps.md)。客户机保持暂停，转储记录的是它暂停时的状态。

客户机继续运行时，它的时钟会重新设为 Mac 的时间。用上述任一方式停止已暂停的虚拟机时，会先让客户机继续运行，因此它仍会正常关闭。暂停时间过长可能超过客户机所连接服务器的超时时间，就像 iPhone 长时间休眠一样。

## 手动运行各个阶段

排查问题或重复某个阶段时使用。`restore` 与虚拟机通信期间，要让 DFU 启动保持运行：

```sh
vphone-cli vm new myphone
vphone-cli fw prepare myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
vphone-cli fw patch myphone

vphone-cli vm launch myphone --dfu &
vphone-cli restore myphone
vphone-cli vm stop myphone

vphone-cli cfw install myphone
vphone-cli vm launch myphone
```

在线恢复会在进程内获取票据。离线恢复请参阅 `vphone-cli restore --help` 中的 `--get-shsh` 和 `--offline`。手动流程不会像 `vm create` 那样执行首次启动的 ping 检查。

## 另请参阅

- [模板](../storage/templates.md)
- [设备名称与时钟](device-name-and-clock.md)
- [资料库与备份](../storage/library-and-backups.md)
- [共享磁盘空间](../storage/sharing-disk-space.md)
