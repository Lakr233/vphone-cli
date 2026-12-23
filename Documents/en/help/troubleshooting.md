# Troubleshooting

Find the symptom or error message you see, then follow the fix under it. For network problems, see [Networking](../networking/overview.md).

## `host preflight` fails, or the VM does not start

vphone runs only on a physical Apple Silicon Mac with macOS 15.2 or newer. Run the preflight from the `VPhone.bundle` you use:

```sh
vphone-cli host preflight
```

It names what is missing. `vphone-hv` does not start inside a macOS VM. If it says that the Mac needs an M2 or M3 chip, install vphone 3.3.0 or newer, which also runs on M1 and M2. A `vphone-hv` without its `com.apple.security.hypervisor` entitlement comes from a damaged or re-signed bundle; install the bundle again.

## `vm create` printed vphoned success, but no VM is running

That is expected. Creation starts a temporary GUI boot, sends a real ping, and stops that boot before returning. Start the VM for use:

```sh
vphone-cli vm launch <name>
```

Add `--detach` to get your terminal back once vphoned answers; the VM's output goes to `~/Library/Logs/vphone-launchpad/<name>.log` (a machine in a library chosen in Host Setup, not the default `~/.vphone/machines` or `VPHONE_LIBRARY_ROOT`, gets `<name>-<digest>.log`, and an older `<name>.log` for that machine is moved to the new name automatically the first time Launchpad needs it). The command exits 1 if the VM exits, panics or does not answer within `--timeout`; a panicked or timed-out VM keeps running until `vphone-cli vm stop <name>`.

## Stuck at "Press home to continue"

Click the Home button in the VM window's title bar. The current JB workflow does not install a VNC server.

## App exits with `EXC_GUARD` / `GUARD_TYPE_MACH_PORT`

The kernel patch `kernel-boot-thread_guard_violation` stops fatal Mach port guard delivery. It applies only on an iOS 16, 17 or 18 base; an iOS 18 base needs it to boot, and every preset turns it on there. Other bases cannot select it, so an app that trips this guard on a 26.x base still exits. See [issue #291](https://github.com/Lakr233/vphone-cli/issues/291).

## The VM window stays black on iOS 27.3

`VPhone.bundle` 3.2.2 and earlier cannot show iOS 27.3 on cloudOS 27.2, the default pairing. The guest runs, and its screenshots show the picture. Version 3.3.0 fixes this. An existing machine keeps its data and does not have to be created again. The update takes about 30 seconds and needs 10 GB of free disk space.

In Launchpad, [move the machine to the new version](../get-started/downloads.md#move-your-machines-to-a-new-series) with **Update guest environment** on. If the machine already runs with it, stop the machine and choose **Update Guest Environment** in its menu.

In Terminal, with the `vphone-cli` of the new bundle:

```sh
vphone-cli vm stop myphone
vphone-cli cfw update-environment myphone
vphone-cli vm launch myphone
```

## The Mac's keyboard does nothing in the guest

`VPhone.bundle` 3.0 to 3.2.2 lost every key. Update an existing machine to 3.3.0 as described above. If the keyboard still does nothing, check that **Device > Input > Use Hardware Keyboard** is on.

## Restore or first boot fails

- In a manual flow, keep the VM in DFU until `restore` exits.
- Check that online ticket requests can reach Apple.
- For the complete pipeline, rerun `vm create` with a **new name** and `-v` for tool detail.
- Avoid creating VMs in parallel when memory or disk is tight.
- Before combining an iPhone IPSW with a PCC image, check [Firmware compatibility](../firmware/compatibility.md).

## The guest boots, but vphoned does not answer during creation

The first-boot check times out after 300 seconds. Creation uses a GUI boot because a newly restored guest may not bring up vphoned during its first headless boot. See [Create and run](../machines/create-and-run.md) for what the success marker proves.

## `Mounting the guest volume … did not finish`

Creating a machine, `cfw install` and `cfw update-environment` mount the guest's volumes from its disk image. macOS treats that image as a removable volume, and on a Mac where VPhone has not been allowed to access removable volumes it shows a privacy prompt and holds the mount until someone answers. vphone stops a mount that has not finished after 120 seconds and reports this error. Allow VPhone in the prompt, or turn on Removable Volumes for VPhone in System Settings > Privacy & Security > Files and Folders, then run the command again. On a Mac you reach only remotely, allow it once at its screen or over Screen Sharing before you run these commands unattended.

## Xcode or Instruments lists the guest as offline

A guest that is not listed at all has to be attached first; see [Xcode and Finder](../machines/xcode-and-finder.md).

CoreDevice pairs a guest as a wired device, but keeps its tunnel up only while a program holds it. Without the tunnel, `xcrun xctrace list devices` lists the guest under "Devices Offline", and `xctrace record --device <UDID>` waits for the device to boot and gives up after about 30 seconds. Instruments offers to connect only network devices, never a wired one.

Have `vphone-hv` hold the tunnel open while the guest runs:

- In the VM window, choose **Diagnostics > Keep Developer Tunnel Open**. It applies at once and is saved to the machine.
- Or, from Terminal:

  ```sh
  vphone-cli vm config <name> --developer-tunnel on
  ```

  This applies from the next start. `vm info` shows the setting as `developer tunnel`.

Once vphoned answers, `vphone-hv` runs `/usr/bin/devicectl` against the guest and starts it again whenever it exits. On a Mac without `/usr/bin/devicectl`, the VM log shows one `[developer-tunnel]` line and the tunnel is not held.

A bundle without this setting can hold the tunnel from Terminal instead. Take the guest's UDID from `vphone-cli vm info <name>` and leave the command running:

```sh
/usr/bin/devicectl device notification observe --device <UDID> \
  --name com.vphone.keepalive --session-timeout 3500 --timeout 3600
```

`--session-timeout` must be less than `--timeout`. The command exits after an hour; run it again then.

For a minute or so after the tunnel comes up, `xctrace record --attach` can fail with `Cannot find process matching name` or `Cannot find process for provided pid`. Wait, then try again.

## See also

- [Host setup](../get-started/host-setup.md)
- [Create and run](../machines/create-and-run.md)
- [Firmware compatibility](../firmware/compatibility.md)
