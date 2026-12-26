# Host link: the Mac on the guest's subnet

Why `vm config --host-link` is built the way it is, and what was measured.
User-facing behaviour is in `Documents/en/networking/host-link.md`; the code is
`VPhoneHypervisor/vphone_hv_host_link.c`, planned by
`VPhoneNetworking.hostLink(port:on:)`.

Tested on 2026-12-25: Apple M2 (16 GB), macOS 27.3.1, usbip-macos 0.1.0, two
iOS 26.6.2 (23G90) guests on the roothide bootstrap with OpenSSH, one on the
default network and a `--new-identity` clone on `192.168.128.3/24`.

## The problem

Since 3.0 the guest's NIC ends inside `vphone-hv`, in `VPhoneUserspaceNetwork`.
The Mac has no interface on `192.168.127.0/24`, so nothing on the Mac can open
a connection to the guest's address: only `--forward` rules reach it. The guest
reaches the Mac through the gateway, which leads to the Mac's loopback.

Without entitlements, root or a kernel extension, the one way to give macOS a
new network interface is a USB device. usbip-macos, the client
`vm usbip` already uses, holds `com.apple.developer.usb.host-controller-interface`
and plugs any USB/IP device into macOS. macOS 27 binds its own CDC-ECM driver to
a device with a Communications interface of subclass 6, and runs DHCP on the
new interface without asking (`ipconfig getsummary` shows `ConfigMethod : DHCP`).

The interfaces that come with the guest's own USB device (`vm usbip`) are not
enough: the guest's USB Ethernet and RemoteXPC NCM functions carry IPv6
link-local addresses, and an IPv4 link-local one on the first, never the
guest's `192.168.127.3`.

## Design

`vphone-hv` exports a second USB/IP device of its own, a CDC-ECM adapter, on a
port of `127.0.0.1` from `config.plist` (`networkConfig.hostLinkPort`). It
reuses `vphone_hv_usb_ip.c` for the protocol and the same-user check of
`vphone_hv_usb_export.c`. A switch sits between `net_fd` and virtio-net;
virtio-net itself is unchanged and the link is absent without a port.

- The userspace network never sees the Mac. It learns the guest's MAC from
  any frame whose sender is not the gateway, and its DHCP hands out the guest's
  lease, so Mac frames go to the guest only.
- The switch answers the Mac's DHCP itself, with the subnet's lowest free
  address, the gateway as server identifier, an infinite lease, and no router
  or DNS option. macOS still lists the server identifier as the interface's
  router and ARPs for it; the switch does not answer that ARP, so the router is
  never verified and the Mac's default route stays where it was (checked with
  `netstat -rn` on both links).
- The adapter's MAC is the guest's with the low bit of the last octet flipped
  and the local bit set, so two machines' adapters differ. When that is the
  gateway's `02:00:00:00:00:01` (a guest MAC of `02:00:00:00:00:00`), the next
  bit is flipped too: the switch sends frames for the adapter's MAC to the Mac
  only, so the guest's frames for the gateway would never reach the userspace
  network. The MAC is set before the switch's thread starts, which reads it.
- A frame for the Mac ends with a short bulk IN read. One that fills a read in
  whole 512-byte packets is followed by an empty read, the zero-length packet a
  USB device sends; without it the frame could not be told from the first part
  of a longer one.
- One thread runs the sockets, the protocol and the switch. The adapter
  survives a guest reboot: `vphone_host_link_detach()` and the next attach swap
  the switch's sockets while the USB/IP client stays connected.
- A network mode switch while the guest runs (`vm network --mode`) takes the
  same path. `vphone_hv_session_set_net_fd` attaches the new userspace network
  to the switch and points virtio-net at the switch's new socket; mode none
  detaches the switch and leaves the adapter plugged in. The port stays in
  `config.plist` in mode none, as port forwards do, and a machine that started
  in none starts the switch and the client when it gets a network. nat and
  tunnel use one subnet for one configuration, so the Mac's address does not
  change with the mode.

## Attaching at launch

`vphone-hv` starts usbip-macos itself (`VPhoneHostLinkClient`), so `vm launch`
is the only command. It never downloads the client: it takes the release
Launchpad installs, from Launchpad's folder or Applications, checked as
Launchpad checks it. The pinned release, the signature requirement and the
check moved from Launchpad to `VPhoneKit/VPhoneCoreKit/Process/VPhoneUSBClient.swift`,
and Launchpad's types are thin wrappers over them, so a new release is still
pinned in one place. The client is started suspended
(`VPhoneDetachedProcess`), its process is checked, and only then does it run.

The adapter lives as long as the engine, and so does the client: there is one
for the process, kept through `teardownForRestart`. A client that exits is
started again after 5 s, doubling up to 60 s while clients keep exiting at once.

A client starts only on the port the switch listens on, which
`vphone_hv_session_host_link_port` reports. If another process holds the port,
for example a second machine given the same `--host-link`, the switch logs
`cannot listen`, the machine runs without the link, and no client starts: one
would take the other machine's adapter, and stopping this machine would unplug
it. The next attach, after a guest restart or a mode switch, tries the port
again.

The exit handler signals the client's pid under a lock. The thread that waits
for the client waits with `waitid(…, WNOWAIT)`, clears the pid under the lock,
and only then reaps it, so the handler never signals a pid the system has given
to another process. `applicationWillTerminate` stops the client and its retries
before it turns the run loop to finish recordings and memory dumps.
Its output goes to the machine's log, the file `vm launch` opened as vphone-hv's
standard output.

Tested with the client in `~/Applications`: the adapter was plugged in and had
its address by the time `vm launch --detach` returned, 5 s after it started; a guest reboot kept the same client process and
interface; killing the client unplugged the adapter and it was plugged in again
8 s later; `vm stop` ended the client and removed the interface.

## Dropped frames

The first version dropped a frame for the Mac when its 256-frame queue was
full. A 100 MB `ssh … dd` from the guest to the Mac dropped 48 frames. TCP
recovered, but nothing needed to be lost:

- While the Mac's queue is full the switch stops reading the guest's socket,
  whose 4 MiB buffer holds the rest.
- A frame the guest's socket refuses (`EAGAIN`, `ENOBUFS`) is held: a bulk OUT
  transfer from the Mac stays open, which stops the Mac sending more, and a
  frame from the userspace network stops the switch reading that socket. The
  socket gives no signal when it has room, so held frames are retried every
  millisecond.
- After 250 ms a stuck side no longer holds the others back: its frames are
  dropped and counted. A USB/IP client that stops reading cannot cut the guest
  off from the userspace network.

After the change, 300 MB guest to Mac and 100 MB Mac to guest dropped nothing
(`frames to the Mac 233077, from the Mac 103287, dropped for the Mac 0, for the
guest 0` in the VM log).

## Measurements

| Check | Result |
| --- | --- |
| `ping 192.168.127.3` from the Mac | 0 % loss, about 1.2 ms on an idle guest |
| `ssh root@192.168.127.3`, any guest port | Works; the guest sees `192.168.127.2` as the peer |
| A port with no listener | Refused at once (RST) |
| Guest to `192.168.127.2` | Works, as well as through the gateway |
| 100 MB over ssh, guest to Mac | 53.9 and 55.6 MB/s on the link, 53.0 and 55.2 MB/s through `--forward` |
| Unplug and plug the client | The interface goes and comes back with the same address |
| Guest reboot (`system.reboot`) | The interface stays; ssh answers again 16 to 17 s after the guest's boot time |
| `vm network --mode` nat → tunnel → none → nat | The interface and `192.168.127.2` stay throughout; ping and ssh work in nat and tunnel, nothing answers in none |
| Started in none, then `vm network --mode nat` | The switch starts listening at the switch of mode; the adapter plugged in then reaches the guest |
| Two machines on `192.168.127.0/24` and `192.168.128.0/24` | `en7` and `en8`, one route each, ssh and guest internet on both |

## Limits

- A VM's adapter goes when `vphone-hv` exits and comes back with the next
  start. Without the client in Launchpad's folder or Applications, it has to
  be attached by hand; the log gives the command.
- Two machines on one subnet would give macOS two interfaces for one route, so
  the manual asks for a subnet per machine. One adapter shared by several
  machines would need a switch outside the VM processes.
- Launchpad has no control for the setting yet; `vm config` is the only way to
  set it.
- The adapter borrows the IDs of Linux's CDC Ethernet gadget, `0525:a4a1`.
