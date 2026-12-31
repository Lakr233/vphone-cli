# 远程磁盘

虚拟机的磁盘可以不是文件夹里的 `Disk.img`，而是 NBD（网络块设备）服务器上的一个导出。适用于由存储系统统一提供大量虚拟机磁盘的场景：先把模板的磁盘复制到存储端，再围绕每份副本创建虚拟机。vphone 不会创建、复制或删除导出。

这里的 NBD 没有加密，也没有身份验证。只在可信的网络上提供服务。

## 准备状态文件

只有磁盘还不能启动。请自行创建虚拟机的文件夹，里面只放 `MachineState/`，它可以是一个挂载的卷。从模板文件夹（`~/.vphone/machines/.templates/<id>/`）复制以下内容，该模板必须是导出磁盘的来源：

| `MachineState/` 中的内容 | 是否需要 | 说明 |
| --- | --- | --- |
| `SEPStorage` | 是 | Secure Enclave 状态，必须与磁盘匹配 |
| `nvram.bin` | 是 | 启动固件和客户机的 NVRAM |
| `hv-fw/` | 是，整个文件夹，包括隐藏的 `.staged-manifest` | 内核和启动固件，约 45 MB。使用本地磁盘的虚拟机会从磁盘中读取它们。 |
| `PatchPlan.plist`、`PatchReceipt.plist`、`restore-info.json` | 建议提供 | 客户机包含的补丁和版本。缺少时内存气球保持关闭，`vm info` 不显示版本。 |
| `PatchSelection.plist`、`PatchPreset.plist` | 模板中有则提供 | 模板的补丁选择 |

旧版 vphone 制作的模板可能没有完整的 `hv-fw/`。请从它克隆一台虚拟机，启动并停止一次，然后复制克隆的 `hv-fw/`。

虚拟机启动过之后，每台的 `SEPStorage` 都不相同。`hv-fw/` 只会被读取，不会改变。

## 创建虚拟机

```sh
vphone-cli vm create phone1 \
  --remote-disk nbd://192.0.2.10:10809/phone1 \
  --from-manifest template-config.plist \
  --nbd-timeout 120 --disk-epoch "$epoch" \
  --skip-first-boot --cpu 4 --memory 6144
```

- `--from-manifest` 是模板的 `config.plist`。虚拟机沿用其中的设置。除非[保留身份](#移到另一台-mac)，否则它会在首次启动时成为一台新设备，与使用 `--new-identity` 的克隆相同。
- `--nbd-timeout` 为 60 到 600 秒，表示服务器失联后客户机的磁盘等待多久。超过这个时间，磁盘就永久失效。
- 同一个卷的两个地址用逗号分隔：`nbd://192.0.2.10/phone1,nbd://192.0.2.11/phone1`。如果一台服务器失联，或者仍可连接但报告 I/O 错误或不再应答，虚拟机会切换到另一台，并重新发送尚未确认的写入。它会在两者之间轮流尝试，直到有服务器正常工作，或从第一次错误算起超过 `--nbd-timeout`。只有一个地址时，写入遇到 I/O 错误会让磁盘立即失效。
- 不会复制、下载或启动任何内容。命令失败时，文件夹保持原样。

`--json` 会输出新虚拟机的信息，其中包括 `identity_kept`，以及列出缺少的建议文件的 `missing_records`。

启动、停止和列出虚拟机的方式与其他虚拟机相同。`vm stop` 最多等待 NBD 超时时间再加 20 秒（有两个地址时加 80 秒），因为虚拟机要先写回服务器尚未确认的数据，提前终止会丢失这些写入。如果无法写回，虚拟机会输出 `DATA LOSS` 并以 3 退出。

## 读缓存与 epoch

客户机读取的内容缓存在虚拟机文件夹的 `RemoteDisk.cache` 中，上限为 4096 MB 或 `--disk-cache-mb` 指定的大小。

`--disk-epoch` 是最长 255 字节的文本，代表卷本身及其写入代次，例如 `<volume>/<generation>`。只要 epoch 相同，下次启动就会复用缓存，即使 URL、导出名称或两个地址的顺序不同。不提供 epoch，缓存每次都从空开始。

> [!WARNING]
> vphone 完全信任 epoch，无法检查它是否正确。不要让两个卷使用同一个 epoch；只要这台虚拟机以外的任何东西可能写过该卷，就必须更换 epoch，例如另一台 Mac 运行过它、恢复了备份或做过回滚。否则客户机会读到错误或过时的数据块，文件系统可能因此损坏。

虚拟机被强制终止时，缓存也会作废。

## 指向另一个导出

```sh
vphone-cli vm storage phone1              # 或加 --json
vphone-cli vm storage phone1 --disk nbd://192.0.2.11/phone1 --nbd-timeout 120 --disk-epoch "$new_epoch"
```

虚拟机必须已停止，而且导出中必须是同一个卷，因为它的 `SEPStorage` 不适用于其他卷。使用 `--disk` 而不带 `--disk-epoch` 会清除 epoch。省略其他选项时保留原值。只要 epoch 不变，缓存就会保留。

## 移到另一台 Mac

首次启动会为虚拟机生成身份，即 ECID（UDID 由它得出）和 MAC 地址，并在客户机运行之前写入 `MachineState/identity.plist`。要在另一台 Mac 上以同一台设备的身份运行：

1. 停止虚拟机，并卸载它的 `MachineState`。
2. 在另一台 Mac 上创建空的虚拟机文件夹，把同一个 `MachineState` 挂载到其中。
3. 运行相同的 `vm create` 命令，加上 `--keep-identity` 和新的 epoch。

`identity.plist` 缺失或损坏时，`--keep-identity` 会拒绝执行。只有从未启动过的虚拟机才没有这个文件，此时请去掉该选项。不带该选项时，`vm create` 会删除已有的 `identity.plist`，虚拟机将成为一台新设备。

如果 `config.plist` 与 `identity.plist` 不一致，说明挂载了错误的状态，虚拟机不会启动。身份写入之后，`vm config --mac` 会拒绝执行。

> [!WARNING]
> 不要在两台 Mac 上同时运行同一台虚拟机。vphone 无法得知另一台 Mac 的情况。

## 删除

`vm delete` 会删除虚拟机的文件夹和缓存，不会联系服务器。如果 `MachineState` 是挂载的卷，它会拒绝执行且不做任何更改，请先卸载。此时 `vm rename` 也会拒绝。

## 需要本地磁盘的操作

以下操作会拒绝执行并给出说明：`vm clone`、`vm snapshot`、`vm rebase`、`vm export`、`vm template setup`、`adopt` 和 `trim`、`vm launch --dfu`、热快照、`restore`、`cfw install` 和各个 `cfw update-` 命令、`fw prepare`、`patch`、`set-patches` 和 `kernelcache`，以及单独执行 OTA 安装。请在虚拟机停止时，在存储端对卷和它的 `MachineState` 一起做快照或复制。要更换固件，请修改模板，然后重新复制它的磁盘。

外部存储协调器可以在调用 `fw ota` 时传入 `--operation-id`，并在 checkpoint 阶段提供 `--external-snapshot`。协调器须独占存储，将磁盘和 `MachineState` 一起快照、恢复，并校验从临时目录写回的数据。仅靠 CLI 无法完成这类更新。远程磁盘虚拟机也支持只读的 `fw ota-preflight` 和 `fw ota status`。

## 另请参阅

- [模板](templates.md)
- [资料库与备份](library-and-backups.md)
