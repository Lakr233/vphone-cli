# Bluetooth HCI Transport

Hardware Bluetooth gives a guest's `bluetoothd` a real Bluetooth controller: a USB Bluetooth dongle plugged into the Mac, given to one VM while it runs. The guest then scans, pairs and connects with that dongle's radio. The Mac's built-in Bluetooth cannot be used. Music streaming (A2DP) to a headset works. Voice audio over SCO or isochronous links, such as calls and a headset microphone, is not carried.

The shim in the guest listens on a guest socket that only `vphoned`, running as root, can reach. `vphone-hv` connects to it through the guest tunnel, independent of `--api-listen`, and passes every packet between the guest and the dongle. Guest apps cannot reach the socket, and nothing is exposed to the host network.

It needs an iPhone guest on iOS 26 or later and a standard USB Bluetooth dongle. It is off by default, and a guest without it is unchanged.

It cannot be selected together with `system-bluetoothd-cfw-btvc_le_connection`; the installer refuses that pair, so block the one you do not want with `fw set-patches`.

## Turn it on

1. Select the patch for the machine. This blocks the conflicting Bluetooth patch and allows the transport:

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
   ```

2. Write it to the guest's disk:

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. Turn on hardware Bluetooth for the machine, or pass `--hardware-bluetooth` to `vm create` when you create it:

   ```sh
   vphone-cli vm config myphone --hardware-bluetooth
   ```

Plug in the dongle and start the machine. `vm info myphone` shows `hardware bluetooth: on`.

## Choosing the dongle at boot

Before the machine starts, `vphone-hv` looks for USB Bluetooth dongles. It only reads the USB registry, and it never takes a dongle that macOS, a driver or another process is using.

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
> The connection is not encrypted and carries pairing keys. Use a controller on this Mac or on a network you trust.

If the controller cannot be reached, the guest starts anyway, without Bluetooth, and `vphone-hv` keeps trying. No window tells you. The reason is in the output of `vm launch`, or with `--detach` in the log file whose path it prints:

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

Tested with an iPhone guest on iOS 27.2 and a stand-in for a controller on the same Mac: packets go both ways. No real controller has been tested. RootCanal does not work with it as it is.

## The capture file

To record the traffic, turn on capture. It takes effect on the next start:

```sh
vphone-cli vm config myphone --bluetooth-capture
```

While the machine runs, `vphone-hv` writes every packet between the guest and the dongle to `bluetooth-hci.btsnoop` in the machine's folder. Wireshark opens it. The file holds all HCI traffic, including pairing and encryption keys, so it is readable only by the user who started the machine (mode 0600). It is created afresh each time the machine starts, and keeps growing across guest reboots within that run. Turn capture off with `--no-bluetooth-capture`; with capture off, no file is written.

## Turn it off

1. Put the original patch back and block the transport:

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
   ```

2. Write it to the guest:

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. Turn off hardware Bluetooth:

   ```sh
   vphone-cli vm config myphone --no-hardware-bluetooth
   ```

This restores the stock `bluetoothd` and removes the transport library from the guest.

For the implementation, see [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md).

## See also

- [Create and Run a VM](create-and-run.md)
- [Package Environment](package-environment.md)
