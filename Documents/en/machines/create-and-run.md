# Create and Run a VM

Create, start and stop VMs with `vphone-cli` in Terminal. Use this page when you work without Launchpad, script VM creation, or need to repeat one stage of the process.

VMs are stored in `~/.vphone/`. Run `vphone-cli <group> --help` to see all commands.

## Create a VM

You need an iPhone17,3 restore IPSW and a compatible PCC/cloudOS IPSW, as local paths or URLs. [Compatibility](../firmware/compatibility.md) lists the pairs verified so far.

```sh
vphone-cli host preflight
vphone-cli vm create myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
```

Creation runs these stages: prepare, firmware patch, online DFU restore, host-mounted CFW installation, first GUI boot.

- It needs network access for the restore ticket.
- `vm create` runs as you, without `sudo`. It mounts the guest disk without root and, once the disk is unmounted, writes the guest's file owners and modes back into the image.
- The default virtual disk is 64 GB.

Success ends with `[+] First boot: vphoned ping succeeded.` and `CFW VM created; vphoned connected. Guest user environment is untouched.` The VM is then stopped.

### Options

| Option | Effect |
| --- | --- |
| `--iphone-version`, `--iphone-build` | Resolve the iPhone IPSW instead of passing `--iphone-source`, as `fw prepare` does, for `--device` (iPhone17,3 by default). |
| `--cloudos-source` omitted | Use the cloudOS the catalog recommends for that release, as `fw catalog` lists it. |
| `--disk-size` | Virtual disk size in GB (default 64). |
| `--preset` | Patch preset name, or path to a preset plist (default `standard`). Run `fw patches` to see what each one applies. |
| `--cpu` | CPU cores (default 8). |
| `--memory` | Memory in MB (default 8192). |
| `--network` | `nat` (default), `tunnel` or `none`. |
| `--unlock-at-startup` | `on` or `off` (default). |
| `--no-template` | Build the VM on its own instead of cloning it from a template. |
| `--skip-first-boot` | Leave out the final boot, for a caller that boots the VM itself. |
| `--bootstrap roothide` | Install a package environment during the first boot. See [Package Environment](package-environment.md). |
| `--krw` | Let programs in the guest read and write kernel memory, for research. iPhone and iPad only. See [Kernel reads and writes](#kernel-reads-and-writes). |
| `--keep-artifacts` | Keep the large prepared restore tree. Leave it out when disk space matters. |

`--cpu`, `--memory`, `--network` and `--unlock-at-startup` set the same `vm config` settings on the new VM.

### Templates

By default the pipeline builds a [template](../storage/templates.md) and clones the VM from it. The next `vm create` with the same options clones from that template instead of restoring again.

### Patches and firmware preparation

The firmware workflow has one mode. It patches the boot chain and guest system, installs vphoned, and leaves the user environment empty: it does not install Sileo, apt, TrollStore, an SSH server or a VNC server. A patch preset selects which patches apply; `vphone-cli fw set-patches` with `--block` or `--allow` turns single patches off or on.

Before patching, creation prepares the firmware: a temporary cloudOS restore supplies the GPU driver, and a cloudOS without vphone600 components needs a rebuilt kernelcache. See [Firmware Preparation](../firmware/firmware-preparation.md). To create several machines from one list, see [Many Machines](../storage/many-machines.md).

### Kernel reads and writes

`vm create --krw` is for security research. It links [libvmapplekrw](https://github.com/owngoal-dev/libvmapplekrw) into the guest's kernel, and installs its command and a plugin for libkrw:

```sh
vmapplekrw info                    # where the kernel is, and its slide
vmapplekrw kr64 <address>          # read 64 bits
vmapplekrw kw64 <address> <value>  # write 64 bits
```

It stands for a kernel an attacker already controls, and turns off none of the kernel's protections. A write to a protected page panics the guest, as it would on a phone, and so does an address that is not mapped.

- It works with the `standard`, `experimental` and `minimal` presets and every cloudOS that `fw catalog` offers for an iPhone or iPad.
- The kernel has to be linked with the tools Apple used for it. The first time, that downloads about 1 GB unless your Mac has them.
- A VM with `--krw` is never cloned from a template made without it, nor the reverse.
- Other programs in the guest can use it too. Keep nothing private on such a VM.
- In Launchpad, enable **Kernel read and write (libvmapplekrw)** under **New Machine > Advanced Options > Patches > Preset Options** when creating an iPhone or iPad machine.

To add it to a VM you already have, stop the VM and run:

```sh
vphone-cli fw set-patches myphone --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools
vphone-cli cfw update-kernel myphone
vphone-cli cfw update-environment myphone
```

`fw set-patches` replaces the VM's earlier `--allow` and `--block` choices, so repeat those you want to keep. A VM with the `minimal` preset cannot be changed this way; create a new one.

## Start and stop

```sh
vphone-cli vm launch myphone  # start the VM window and keep it running
vphone-cli vm launch myphone --detach  # start it in its own session and return once vphoned answers
vphone-cli vm stop myphone    # run from another terminal to stop it
```

Plain `vm launch` does not wait for vphoned. The VM window and menu provide Home and power keys, app installation and file browsing. `vm launch --headless` boots without a VM window or menu bar.

`vm launch --enable-feature phyrw` (and `boot --enable-feature phyrw`) turns on the opt-in `HVC #0` physical memory interface (`libvmapplephyrw`) for that launch only: it lets the guest read and write all physical RAM and mounted MMIO registers and query kernel layout metadata, bypassing guest page tables, PPL, SPTM and KTRR. It is off by default, is never saved to `config.plist` or patch manifests, and is unavailable with `--dfu`. Build the guest tool on demand with `make -C VPhoneGuestComponents libvmapplephyrw`.

In Launchpad, turn on **Physical Memory Access** under **General > Advanced** in the stopped machine's inspector before starting it (it applies to that launch only, requires a Core Bundle with `--enable-feature`, and is never saved to `config.plist`); you still need to build `vmapplephyrw` and copy it into the guest to run it.

To see an iPhone, iPad or Apple Watch guest in its device, choose **Device > Display > Show Device Frame**. The device's rounded corners cut the corners of the screen, as on the real one. The buttons of the device work, except the ring switch of older iPhones: hold one with the mouse for as long as you would hold the real one. Drag the device to move the window.

To type in the guest, click its window and use your Mac's keyboard. The guest hides its on-screen keyboard with the first key, as an iPhone with a keyboard does; **Device > Input > Toggle Software Keyboard** brings it back. To keep the Mac's keyboard out of the guest, turn off **Device > Input > Use Hardware Keyboard** and restart the VM.

`vm launch --detach [--timeout <seconds>]` starts the VM in its own session, so closing the terminal does not stop it, and waits for vphoned. It prints `pid <n>` and `log <path>`, appends the VM's output to `~/Library/Logs/vphone-launchpad/<name>.log` (`<name>-<digest>.log` for a non-default library; truncated at each launch, the file `vphone-launchpad-cli vm log <name>` reads), then `vphoned answered after <n>s` and exits 0. It exits 1 if the VM exits first, or if the log shows a kernel panic or `--timeout` (default 300) passes before vphoned answers. A panic or timeout leaves the VM running; stop it with `vphone-cli vm stop <name>`. A machine already in use is refused with exit 1, and `--detach` is unavailable with `--dfu`.

An iPhone Duo guest can have an external display: choose **Device > Display > External Display**. It shows the guest's screen, or the content of its own that an app puts on external displays. An app built with the iOS 27 SDK has to register that content with `UISceneAccessory`; in tests with iOS 27.2 it was often mirrored even then.

These all shut the guest down cleanly (vphoned `system.shutdown`):

- closing the VM window
- ⌘Q
- `vm stop`
- Control-C in the `vm launch` terminal

The VM ends once the guest has stopped, or after 15 seconds if it has not. A guest vphoned cannot answer for, such as one in DFU or still starting up, is turned off at once, as pulling the power would. A second Control-C turns it off without waiting.

`vm stop` ends only the machine's own process, `vphone-hv`. Another program that has the disk open, such as Launchpad measuring its size, Spotlight or a backup tool, is named and left running. `vm stop` then waits about 3 seconds for the machine's files, control socket and launch lock to be released. It prints `stopped` and exits 0, or names what is still held on stderr and exits 1.

## SSH Ramdisk

Boot a stopped machine into a self-contained SSH Ramdisk (`rd=md0`) with the persistent virtual disk and SEP attached so you can inspect or modify System (`/mnt1`), Data (`/mnt2`), Preboot (`/mnt6`), and xART (`/mnt7`) while iOS is not running:

```sh
vphone-cli vm launch myphone --ramdisk [--ipsw /path/to/Restore.ipsw] [--ssh-port <port>] [--headless] [--detach]
```

- The ramdisk image is extracted on demand from a matching local IPSW in `~/.vphone/ipsws` (or the path given to `--ipsw`) and cached under `~/.vphone/ramdisks/`.
- Without `--headless`, `vphone-hv` opens a built-in terminal window connected to the ramdisk. With `--detach`, `vm launch` waits for the SSH banner and prints the connection command.
- Launchpad exposes the same workflow under **Start in SSH Ramdisk** (`⇧⌘↩`), prompting for an IPSW when none is cached locally and opening its built-in SSH terminal once ready.
- Authentication uses the generated Ed25519 key at `~/.vphone/ssh/id_ed25519` (plus any `~/.ssh/id_*.pub` keys), or password `alpine` as fallback.
- Inside the ramdisk shell, run `mount_filesystems` to mount `/mnt1`, `/mnt2`, `/mnt6`, and `/mnt7`, `snaputil -l /mnt1` to inspect APFS snapshots, and `unmount_filesystems` before stopping the VM. Both `scp` and `sftp` are supported over the forwarded loopback SSH port.

## Control socket

Each running VM has a control socket at `vphone.sock` in its folder (`~/.vphone/machines/<name>/vphone.sock`): one JSON line in, one JSON line out. Connections are served concurrently, and the socket also exists for a VM without a window, where `tap` and `swipe` go through vphoned's touch injection and screen images come from the guest.

Besides `tap`, `swipe`, `key` and `screenshot`, an `rpc` request calls any vphoned method in the [API reference](../../../Research/vphoned_http_api.md):

```sh
printf '%s\n' '{"t":"rpc","method":"device.info","params":{}}' | nc -U ~/.vphone/machines/myphone/vphone.sock
```

For example, `input.key` with `{"name":"cmd+v"}` pastes, and `input.type` types text. For HTTP and WebSocket access, see [Automation API](automation-api.md). To save the guest's memory, send `memory.dump`; see [Memory Dumps](memory-dumps.md).

To send an app a memory warning, open a UIKit app in a guest with iOS 18 or later and the memory warning patch, and choose **Diagnostics > Simulate Memory Warning**. In a script, wait until the app responds, then use `vphone-cli vm memory-warning myphone --json` or send `memory.warning` over `vphone.sock`; the reply names the app that handled the warning. This does not raise memory pressure or simulate jetsam. It is verified on iOS 27.2.

## Pause and resume

Pausing stops the guest where it is: its apps, its clock and its network connections wait until you resume it, and the Mac's processors are free meanwhile. The guest keeps its memory, but only for as long as the VM runs; a pause is not saved.

- In the VM window, choose **Device > Pause Guest**, and **Device > Resume Guest** to carry on.
- In Terminal: `vphone-cli vm pause myphone` and `vphone-cli vm resume myphone`.
- On the [control socket](#control-socket): `{"t":"pause"}` and `{"t":"resume"}`.

While the guest is paused:

- Its display is dimmed and the window's subtitle says Paused. Taps, keys and the pointer are not passed on, so nothing arrives late when it resumes.
- Requests that need vphoned, such as `rpc`, `screenshot` or `push`, fail and say that the guest is paused.
- A request already under way when you pause, such as a file `push`, waits for the guest. If the pause lasts longer than two minutes, it fails; send it again after resuming.
- A [memory dump](memory-dumps.md) still works. The guest stays paused, and the dump holds it as it stood.

When the guest resumes, its clock is set to the Mac's again. Stopping a paused VM in any of the ways above resumes it first, so the guest still shuts down cleanly. A long pause can outlast the timeouts of servers the guest was connected to, as a long sleep of an iPhone would.

## Run each stage by hand

Use these when you investigate or repeat one phase. Keep a DFU boot running while `restore` talks to it:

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

The online restore obtains its ticket in process. For an offline restore, see `vphone-cli restore --help` for `--get-shsh` and `--offline`. The manual flow does not run the first-boot ping check that `vm create` does.

## See also

- [Templates](../storage/templates.md)
- [Device Name and Clock](device-name-and-clock.md)
- [Library and Backups](../storage/library-and-backups.md)
- [Sharing Disk Space](../storage/sharing-disk-space.md)
