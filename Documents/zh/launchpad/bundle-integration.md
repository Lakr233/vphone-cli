# VPhone bundle 集成

如果你开发的应用程序需要分发或驱动 `VPhone.bundle`（就像 `vphone-launchpad` 那样），请阅读本页。本页介绍 bundle 包含哪些内容，以及集成它的应用程序需要负责哪些工作。

## 构建与验证

```sh
xcodebuild -workspace VPhone.xcworkspace -scheme VPhone \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/XcodeBundle build
```

`VPhone` scheme 会生成 `VPhone.bundle`，`ValidateBundle.sh` 会在构建过程中检查它。

## 如何集成

- 保持 bundle 完整，以进程方式启动 `Contents/MacOS/vphone-cli`。bundle 是可执行文件和资源的容器，不是 macOS App，也不是动态载入的插件。CLI 通过解析自己的可执行文件路径来找到与它配套的 `vphone-hv`。
- 把整个 bundle 作为一个带版本的单元来安装和更新。不要原地改写已签名的二进制文件。
- 下载、版本验证、宿主机授权、安装和更新策略都由你的应用程序负责。开发者工具权限是宿主机上一项独立的决定。
- 虚拟机资料库和缓存位于 `VPhone.bundle` 之外，默认在 `~/.vphone` 下。宿主机上的虚拟机输出使用 `0777` 权限，以便独立的工作站进程访问，包括以 root 身份创建之后。`Disk.img` 内客户机文件系统的权限保持其自身的语义。

## bundle 内容

| 路径 | 作用 |
| --- | --- |
| `Contents/MacOS/vphone-cli` | 不带授权的命令入口 |
| `Contents/MacOS/vphone-hv` | 基于 `Hypervisor.framework` 的虚拟机与窗口进程；仅携带公开的 `com.apple.security.hypervisor` 授权 |
| `Contents/MacOS/libswiftCompatibilitySpan.vphone.dylib` | `vphone-hv` 在 macOS 15 上使用的 Swift 向后部署库 |
| `Contents/MacOS/libvphone-kmutil-shim.dylib` | 注入到经过 ad hoc 签名的 `kmutil` 中，这个 `kmutil` 无需 root 即可链接 kernelcache 组合 |
| `Contents/Frameworks/VPhonePatchKit.framework` | `vphone-cli` 和导入的补丁集所链接的补丁 API |
| `Contents/Helpers/VPhoneLocation.app` | 向 macOS 请求 Mac 的位置并转交给客户机 |
| `Contents/Resources/OpenAVB/OpenAVB.bin`、`Contents/Resources/OpenSEP/OpenSEP.bin` | 每台虚拟机启动所用的启动 ROM 和 SEP ROM |
| `Contents/Resources/guest-resources/vphoned` | 预先签名、带有自己授权的客户机守护进程，旁边还有 `vphoned-tvos`、`vphoned-watchos` 和 `vphoned-visionos`；bundle 中没有未签名的副本 |
| `Contents/Resources/guest-resources/*.dylib` | 客户机库：launchd hook、SystemHook、相机 hook、GPU 编译器插件，以及 [`VPhoneGuestComponents`](../../../VPhoneGuestComponents/README.md) 中列出的修复和设备适配 |
| `Contents/Resources/guest-resources/*.plist` | 客户机启动守护进程配置、相机 hook 和 MISFix 过滤规则 |
| `Contents/Resources` | 本地化字符串和许可证；不附带签名脚本或授权文件 |

`Contents/MacOS` 只包含在 Mac 上运行的程序。`guest-resources` 只包含安装到客户机中的文件，其中每个 Mach-O 都是为 iOS 构建的。`ValidateBundle.sh` 会强制执行这两条规则。

## 签名

所有可执行内容都使用 ad hoc 代码签名，且有意不上传 Apple 公证：`VPhone.bundle` 包含修改固件与客户机系统组件的代码，上传公证容易触发杀毒软件误报。`vphone-hv` 携带公开的 `com.apple.security.hypervisor` 授权，`vphoned` 携带它自己的客户机授权；没有任何宿主机程序携带私有授权。bundle 没有 `CFBundleExecutable`、App 启动器、SMJobBless 辅助程序、安装器、密码提示，也不会自动获取 root 权限。

正因为 `VPhone.bundle` 保持 ad hoc 签名，`vphone-launchpad` 保留了它的 `SMJobBless` 辅助程序与 root 所有的 bundle 存储目录，以便 `vphone-launchpad-launcher` 在共享 Launchpad 的隐私权限前确保 bundle 路径不可被普通用户篡改。如果需要彻底无 `sudo`、无辅助程序且不弹管理员授权的环境，直接手动调用 `VPhone.bundle/Contents/MacOS/vphone-cli` 即可，无需经过 Launchpad。

## 隐私权限

macOS 会代表负责进程请求隐私权限（麦克风、定位），并把授权与该进程的代码签名绑定。

- 如果你在放弃责任的情况下启动 `vphone-cli`，它就会成为 `vphone-hv` 的负责进程。它是 ad hoc 签名的，因此每个新的 bundle 构建都会再次请求权限。
- 如果你把 `vphone-cli` 作为签名稳定的进程的普通子进程启动，且不放弃责任，权限只会请求一次。

Launchpad 采用第二种方式，使用它自己 `Contents/MacOS` 中的 `vphone-launchpad-launcher`。macOS 会把那里的工具归属到外层 App，因此提示、用途说明和授权都属于该 App。在强化运行时下，App 的主可执行文件必须带有对应的资源授权（`com.apple.security.device.audio-input`、`com.apple.security.personal-information.location`）；否则 macOS 会直接拒绝请求，不会询问用户。

## 版本兼容性

Launchpad 只接受与自己同一系列的 bundle，系列是版本号的前两个数字。`VPhoneLaunchpadNames.isCompatibleBundleVersion`（位于 [`VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift`](../../../VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift)）把 bundle 的版本与 Launchpad 自身的版本进行比较，没有单独的最低版本。Launchpad 3.0.y 接受所有 bundle 3.0.x，并拒绝 2.x 以及 3.1 或更新的版本。同一系列内的补丁版本在两个方向上都可以互换。Launchpad 依赖的 bundle 内容（`vphone-cli` 的参数或输出、bundle 布局或回执）一旦改变，就需要新的次版本号，也就是开启一个新系列。

## 另请参阅

- [Core Bundle 与本地构建](core-bundles.md)
- [Launchpad 命令行](launchpad-cli.md)
- [宿主机设置](../get-started/host-setup.md)
