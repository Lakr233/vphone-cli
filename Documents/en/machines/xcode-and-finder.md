# Xcode and Finder

A guest's USB port exists only inside `vphone-hv`, so a running guest does not appear in Finder, in Xcode or in `xcrun devicectl list devices` on its own. A USB/IP client on your Mac can plug it into macOS, which then treats the guest like an iPhone on a cable. Launchpad does the same with a click, and installs the client for you: see [USB Connection](../launchpad/usb-connection.md). This page is for Terminal.

## What you need

- A guest that has started normally. It does not work in DFU mode or during a restore.
- A USB/IP client for macOS. vphone does not include one. It was tested with [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0, a signed app by another developer that runs without root and without a kernel extension.
- Your Mac unlocked when you attach the guest. While its screen is locked, macOS does not set up the network interface that Xcode and `devicectl` use. If they do not find the guest, unlock the Mac, then detach the guest and attach it again.
- Developer Mode in the guest, to run apps from Xcode. A guest that enforces Restricted Execution Mode cannot use it; see [Cryptexes](cryptexes.md). On machines with the `minimal` or `watchos` preset, versions 3.0 to 3.3.2 cannot turn it on in Settings.
- `VPhone.bundle` 3.4 or later, if `devicectl` or Xcode cannot mount the developer disk image and reports `0xe800010f`. Start the machine with the new bundle; its data and patches stay as they are.

## Attach a guest

1. Make the guest's USB device available. The command prints the port and the command for the client:

   ```sh
   vphone-cli vm usbip myphone --state on
   ```

2. Run the client within 30 seconds, and leave it running:

   ```sh
   /path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p <port> attach --busid 1-1
   ```

3. Pair the guest when Finder, Xcode or `xcrun devicectl manage pair --device <UDID>` asks. Unlock the guest and tap **Trust** in it.

A guest that is still in Setup Assistant pairs at once, without asking.

To detach, stop the client with Control-C, or run `vphone-cli vm usbip myphone --state off`. `vphone-cli vm usbip myphone` prints the current state.

## While the guest is attached

- The machine's own usbmuxd (`vphone-usbmuxd.sock`) reports the guest as detached, and connections through it end. Tools that use `USBMUXD_SOCKET_ADDRESS` find the guest again after you detach. `vphone.sock` and Launchpad are not affected.
- macOS adds the guest's USB network interfaces, as it does for an iPhone.
- If the guest restarts or stops, the client loses it and exits. The guest is not attached again on its own; repeat the steps above.

## Security

USB/IP has no password. `vphone-hv` therefore listens only when you ask, only on `127.0.0.1`, for at most 30 seconds and for one client. It accepts only a program that runs as you.

## Not tested yet

- The Finder and Xcode windows. The Mac's usbmuxd, `devicectl` and `xctrace` were tested.

## See also

- [Create and Run](create-and-run.md)
- [Xcode or Instruments lists the guest as offline](../help/troubleshooting.md#xcode-or-instruments-lists-the-guest-as-offline)
- [Port Forwarding](../networking/port-forwarding.md)
