# Bluetooth HCI Transport

Hardware Bluetooth connects the guest's `bluetoothd` to a controller. By default, one VM uses a USB Bluetooth dongle plugged into the Mac to scan, pair and connect. The Mac's built-in Bluetooth cannot be used. USB carries music (A2DP) but no SCO voice audio. The first discarded SCO packet is logged once per guest connection.

Guest apps cannot access the transport socket. The USB backend exposes nothing to the host network.

This feature requires an iPhone guest on iOS 26 or later and is off by default. A [TCP controller](#use-a-controller-over-tcp) can replace the USB dongle.

It cannot be selected together with `system-bluetoothd-cfw-btvc_le_connection`; the installer refuses that pair, so block the one you do not want with `fw set-patches`.

## Turn it on

With the machine stopped, select the transport patch, write it to the guest's disk, and turn on hardware Bluetooth:

```sh
vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
vphone-cli cfw update-environment myphone
vphone-cli vm config myphone --hardware-bluetooth
```

`vm create` also takes `--hardware-bluetooth`, in place of the last command.

For USB, plug in the dongle and start the machine. `vm info myphone` shows `hardware bluetooth: on`.

## Choosing the dongle at boot

Before the machine starts, `vphone-hv` looks for USB Bluetooth dongles. It never takes a dongle that macOS, a driver or another process is using.

- One free dongle: the machine boots with it.
- Several dongles, at least one free: a window asks which one to use. Dongles in use are shown, but cannot be picked.
- No dongle, or every dongle in use: a window asks whether to boot without Bluetooth. Cancel does not start the machine.

A machine started with `--headless` never asks. It takes the first free dongle, in a stable order, and when there is none the launch fails with a message saying why.

To boot without it, turn it off with `vphone-cli vm config myphone --no-hardware-bluetooth`.

## Tested adapters

| Adapter | USB ID | Bluetooth | Tested |
| --- | --- | --- | --- |
| UGREEN USB Bluetooth 5.3 Adapter (Actions controller) | `10d7:b012` | 5.3 | Scan, pair and connect a headset |
| Generic CSR8510 A10 | `0a12:0001` | 4.0 | Scan, pair and connect a headset |

Other standard USB Bluetooth dongles may work; these two are the ones checked on a live guest.

## Unplugging the dongle

Unplugging the dongle stops Bluetooth in the guest and closes the connection. Plug the same dongle back in and the guest picks it up again when it reconnects, without restarting the machine.

## Use a controller over TCP

Instead of a dongle, the guest can use a controller that speaks H4 over TCP. Turn on hardware Bluetooth as above, then name the controller when you start the machine:

```sh
vphone-cli vm launch myphone --bluetooth-tcp 127.0.0.1:6402
```

The option applies to this start only. Write an IPv6 address in brackets, as in `[::1]:6402`.

> [!WARNING]
> The connection is unencrypted and may carry pairing keys and call audio. Use a controller on this Mac or on a network you trust.

If the controller cannot be reached, the guest starts anyway, without Bluetooth, and `vphone-hv` keeps trying. No window tells you. The reason is in the output of `vm launch`, or with `--detach` in the log file whose path it prints:

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

TCP H4 has been tested only with a compatible simulated controller on the same Mac. No real controller was tested. Experimental bidirectional H4 SCO (`0x03`) for calls and headset microphones has been validated only with `--bluetooth-tcp` on iOS 26.6.2. iOS 27 is untested. The relay tests check packet delivery in both directions. Call audio also depends on the guest build, controller and headset.

RootCanal needs an adapter. SCO over `--bluetooth-serial` is untested. The host discards SCO on USB. H4 ISO (`0x05`) remains unsupported.

## The capture file

To record the traffic, turn on capture. It takes effect on the next start:

```sh
vphone-cli vm config myphone --bluetooth-capture
```

While the machine runs, `vphone-hv` records HCI packets at the guest end of the connection to `bluetooth-hci.btsnoop` in the machine's folder. Wireshark opens it. **The capture may contain call audio as well as pairing and encryption keys.** Only the user who started the machine can read it (mode 0600). It is created afresh each time the machine starts and keeps growing across guest reboots within that run. Turn capture off with `--no-bluetooth-capture` to stop writing the file.

## Turn it off

With the machine stopped, put the original patch back, write it to the guest, and turn off hardware Bluetooth:

```sh
vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
vphone-cli cfw update-environment myphone
vphone-cli vm config myphone --no-hardware-bluetooth
```

This restores the stock `bluetoothd` and removes the transport library from the guest.

For the implementation, see [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md).

## See also

- [Create and Run a VM](create-and-run.md)
- [Package Environment](package-environment.md)
