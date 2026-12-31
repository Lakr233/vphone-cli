# Networking

Each VM has one network mode. This page shows how to pick it, change it while the VM runs, and unplug a running VM's network; the other pages in this section cover tunnel mode, addresses, port forwarding and names.

## Network modes

| Mode | How the guest reaches the internet | Use it when |
| --- | --- | --- |
| `nat` | Through ordinary connections that `vphone-hv` opens on the Mac | The default. |
| [`tunnel`](tunnel.md) | The same way, and the guest's connections can also go through a SOCKS5 proxy | A tool on the Mac has to observe or filter the guest's connections. |
| `bridged` | Directly on a host interface, with its own address on that LAN | Another computer on the LAN has to reach the guest at its own address. |
| `none` | No network: the card stays, its link is down | The guest must stay offline. |

In `nat` and `tunnel` the guest's network card is implemented inside `vphone-hv`, and the guest's connections follow the Mac's routing table like any other app's, so a VPN or a proxy app on the Mac carries them. See [How it works](tunnel.md#how-it-works).

In `bridged`, Launchpad's helper starts `vphone-vmnet-relay` as root. The relay attaches the guest to a host interface (`en0` unless `--bridge-interface` names another). `vphone-hv` stays unprivileged.

While the VM runs, choose **Features → Network → Network Mode** and pick a mode. The guest keeps its network device and moves to the new network without restarting. The choice is saved for the next launch. A mode set in Launchpad or with `vm config` applies at the next start.

In `none` the guest keeps its network card with the link down. Port forwards and the [host link](host-link.md) are not served in `none` and come back when `nat` or `tunnel` is chosen again.

## Choose a mode

In Launchpad:

1. Stop the machine.
2. Choose Settings… from the `⋯` menu or the right-click menu.
3. Pick the mode in the Network section.

New Machine sets the mode under Advanced Options. With one machine selected, Settings… also has Address and Port Forwarding sections.

From the command line:

```sh
vphone-cli vm config <name> --network tunnel
# or through Launchpad
vphone-launchpad-cli exec vm config <name> --network tunnel
```

## Machines reaching each other

In `nat` and `tunnel` modes, running machines on the same subnet reach each other directly over a userspace L2 switch inside `vphone-hv`, including Bonjour (mDNS) and IPv6 link-local (`fe80::`). A virtual Apple Watch pairs with a virtual iPhone this way. Each machine on DHCP automatically receives a distinct address on the subnet (`192.168.127.3`, `.4`, `.5`, …), released when it stops.

A machine that should stay isolated from other VMs can opt out:

```sh
vphone-cli vm config <name> --nat-peers off   # isolate this guest from other VMs
vphone-cli vm config <name> --nat-peers on    # the default
```

In Launchpad it is **Reach other machines** in the machine's Network settings. It applies from the next launch.

## Unplug a running VM

`vm network` acts on a running VM. `--mode` is saved for the next start; the link and conditioner changes are not:

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --mode tunnel # switch the network mode, saved for the next start
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

The guest sees the link drop and come back. The same request is available on `vphone.sock` as `{"t":"network"}`, with `"link":"down"` or `"link":"up"`; `"mode":"tunnel"` switches and saves the mode.

> [!NOTE]
> `vm network --link` and the conditioner options only affect the current run; they do not change the network mode. Use `vm network --mode` or the menu above. `vm config` changes the mode at the next start.

## Network Conditioner

Open **Features → Network → Network Conditioner…** on a running NAT or tunnel VM. **Features → Network** also holds **Cellular Services…** and the mode picker. The settings apply to both directions of that VM's Ethernet traffic, including DNS and DHCP. The Mac, other VMs and the guest control socket stay reachable. Settings last until the VM stops, and follow it when the network mode changes.

```sh
vphone-cli vm network Clementine --profile poor-wifi
vphone-cli vm network Clementine --download 5 --upload 1 --latency 100 --jitter 20
vphone-cli vm network Clementine --inbound-loss 2 --outbound-loss 1
vphone-cli vm network Clementine --json
vphone-cli vm network Clementine --offline
vphone-cli vm network Clementine --online
vphone-cli vm network Clementine --disable-conditioner
vphone-cli vm network Clementine --enable-conditioner
vphone-cli vm network Clementine --reset-conditioner
```

A profile replaces all limits and clears offline mode. Individual options override that profile or update the current limits. Speeds are in Mbps (0 means unlimited). Delay is one way in milliseconds. Use `--inbound-latency` or `--outbound-latency` to override `--latency` and `--loss` for the same percentage in both directions. See `vm network --help` for profile IDs.

`--offline` drops frames while keeping the link up. Use `--link down` separately to unplug the adapter. Disabling conditioning keeps the values. Reset clears them. Queued frames keep their delivery times across edits. Disconnecting or disabling clears the queues.

With Launchpad, use `vphone-launchpad-cli exec --bundle <version> vm network Clementine --profile edge`. Automation clients can send `{"t":"network.conditioner","settings":{"profile":"edge","enabled":true,"offline":false}}` over `vphone.sock`. Omit `settings` to read the current values.

## See also

- [Optional guest SOCKS5 server](../../../Addons/SOCKS5/README.md) for TCP connections and UDP datagrams through a NAT guest.
- [Tunnel mode](tunnel.md): guest connections through a SOCKS5 proxy
- [MAC and IP addresses](addresses.md): the saved MAC and fixed addresses
- [Port forwarding](port-forwarding.md): carry a port on the Mac into the guest
- [Host link](host-link.md): put the Mac on the guest's subnet
- [Names on the network](names.md): the guest's `.local` name and the Mac's name in the guest
