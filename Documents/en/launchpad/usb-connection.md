# USB Connection

Launchpad can connect a running VM to your Mac over USB, so that Finder and Xcode can use it like an iPhone on a cable. [Xcode and Finder](../machines/xcode-and-finder.md) says what running apps from Xcode needs, what changes while a VM is connected, and how to do the same in Terminal.

## Connect and disconnect

1. Start the VM and wait until its Home Screen appears. Keep your Mac unlocked while you connect.
2. In Launchpad, choose **Connect over USB** in the VM's menu, or **Connect** next to **USB Connection** in the inspector.
3. The first time, Launchpad offers to install the USB client described below. Click **Install**. The VM is connected once that is done.
4. If the guest asks whether to trust the Mac, unlock it and tap **Trust**.

Choose **Disconnect USB** to end the connection. It also ends when the guest restarts or stops, and when you quit Launchpad. Launchpad does not connect the VM again by itself. Several VMs can be connected at the same time.

## The USB client

macOS lets a program add a USB controller only with an entitlement that Apple grants to individual developers. [usbip](https://github.com/karstx/usbip-macos), an app by Karolis Stasaitis, has it. It is a separate project and not part of vphone.

Launchpad downloads usbip 0.1.0 from the developer's GitHub release after you click **Install**. It checks the file's SHA-256 digest, the developer's signature and Apple's notarization, and installs the app for your user account only, in `~/Library/Application Support/vphone-launchpad/USBClient`. No administrator password is needed. If usbip 0.1.0 is already in an Applications folder, Launchpad uses that copy.

Launchpad checks the signature again before every start. usbip runs only while a VM is connected and does not open at login.

To remove the copy Launchpad installed, disconnect every VM, then click **Remove** next to **USB Client** in Host Setup.

## If a VM does not connect

- **Needs a Newer Core Bundle:** [Change the VM's Core Bundle](core-bundles.md), then restart the VM.
- **Connect over USB is dimmed:** The guest has not finished starting, is paused, or is in DFU mode. Point at the item to see which.
- **macOS did not allow the USB client to run:** Open System Settings > Privacy & Security, allow usbip, then connect again.
- **Connected, but Xcode or `devicectl` does not find the guest:** See [What you need](../machines/xcode-and-finder.md#what-you-need). The usual reason is that the Mac's screen was locked when the VM was connected.
- **Anything else:** The client's messages are in `~/Library/Logs/vphone-launchpad/<name>-usb.log`.

## See also

- [Xcode and Finder](../machines/xcode-and-finder.md)
- [Core Bundles and local builds](core-bundles.md)
