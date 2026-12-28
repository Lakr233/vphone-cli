# Host link

`--host-link` puts this Mac on the guest's subnet. The Mac then reaches the guest at the guest's own address (`192.168.127.3` when it is the first DHCP machine on the subnet, or `.4` and up when other machines are already running; check `leased_ipv4` in `vphone-cli vm network <name> --json`), on any port, without a forward for each one. It works in `nat` and `tunnel` modes. In `none` the setting stays and the adapter carries nothing until the network is back.

`vphone-hv` offers a virtual USB network adapter on `127.0.0.1`. A USB/IP client plugs it into macOS, which gets an address on the guest's subnet from it by DHCP.

## Turn it on

```sh
vphone-cli vm config <name> --host-link 3241
vphone-cli vm launch <name>
```

`vphone-hv` starts the USB/IP client itself: usbip-macos 0.1.0, the client [Xcode and Finder](../machines/xcode-and-finder.md) uses. It looks for the copy Launchpad installs, then for `usbip.app` in `/Applications` and `~/Applications`, and runs it only if it passes the signature checks Launchpad makes. macOS adds a network interface and gets `192.168.127.2` on it:

```sh
ping 192.168.127.3
ssh root@192.168.127.3
```

If another DHCP machine on `192.168.127.0/24` is already running, replace `192.168.127.3` with this machine's `leased_ipv4` from `vphone-cli vm network <name> --json` (for example `192.168.127.4`).

Without a client that passes, the VM's log says so and gives the command that plugs the adapter in by hand:

```sh
/path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p 3241 attach --busid 1-1
```

The setting applies from the next start. `--host-link off` removes it. `vm info` shows it as `host-link 127.0.0.1:<port>`.

## Addresses

| | Default network | With a fixed address (`--ip`) |
| --- | --- | --- |
| Guest | `192.168.127.3` (or the next free DHCP lease on `192.168.127.0/24`; see `leased_ipv4` in `vm network --json`) | The fixed address |
| Gateway | `192.168.127.1` | The gateway |
| This Mac | `192.168.127.2` | The lowest address of the subnet that is neither the gateway nor the guest |

The subnet needs room for three addresses, so its prefix length must be 29 or less.

Every VM starts on `192.168.127.0/24`. To use the host link on two VMs at once, give each its own subnet, for example `--ip 192.168.128.3` for the second. Two adapters on one subnet would leave macOS to choose one of them for the whole subnet.

## Behaviour

- The adapter stays plugged in while `vphone-hv` runs, also when the guest restarts or `vm network --mode` switches the network. A VM that started in `none` plugs it in once it gets a network. A client that exits is started again a few seconds later. When the VM stops, the client exits and macOS removes the interface.
- The DHCP answer names no router and no DNS server, so the Mac keeps its default route and resolvers on its own network.
- Only the Mac and the guest talk on the link. The Mac's traffic never reaches the gateway, so the gateway address does not answer the Mac there.
- The guest reaches the Mac at the Mac's address on the link, as well as through the gateway.
- Like `vm usbip`, the adapter listens on `127.0.0.1` only and accepts only clients that run as the same user.
- The port must not be a TCP forward's port on `127.0.0.1` or `0.0.0.0`.
- If another process already listens on the port, the VM starts without the host link: its log says `cannot listen on 127.0.0.1:<port>`, and no client is started for it.

## Compared with other ways in

- A [port forward](port-forwarding.md) needs one rule per port, and the connection reaches the guest from the gateway.
- [`vm usbip`](../machines/xcode-and-finder.md) plugs in the guest's own USB device, for Xcode and Finder. The network interfaces that come with it carry IPv6 link-local addresses only. The host link is a separate adapter, and both can be attached at once.

## See also

- [Networking](overview.md)
- [MAC and IP addresses](addresses.md)
- [Port forwarding](port-forwarding.md)
