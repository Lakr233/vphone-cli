# Networking

Each VM has one network mode. This page shows how to pick it and how to unplug a running VM's network; the other pages in this section cover tunnel mode, addresses, port forwarding and names.

## Network modes

| Mode | How the guest reaches the internet | Use it when |
| --- | --- | --- |
| `nat` | Through ordinary connections that `vphone-hv` opens on the Mac | The default. |
| [`tunnel`](tunnel.md) | The same way, and the guest's connections can also go through a SOCKS5 proxy | A tool on the Mac has to observe or filter the guest's connections. |
| `none` | No network device | The guest must stay offline. |

In `nat` and `tunnel` the guest's network card is implemented inside `vphone-hv`, and the guest's connections follow the Mac's routing table like any other app's, so a VPN or a proxy app on the Mac carries them. See [How it works](tunnel.md#how-it-works).

The mode is stored in the VM's `config.plist` and read when the VM starts, so a change applies from the next launch. A machine set to `bridged` in 2.x starts in `nat`, and its fixed address is dropped because it belonged to the LAN; give it a new one with `vm config --ip` if you need one.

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

## Unplug a running VM

`vm network` acts on a running VM, and nothing it does is saved:

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

The guest sees the link drop and come back. The same request is available on `vphone.sock` as `{"t":"network"}`, with `"link":"down"` or `"link":"up"`.

> [!NOTE]
> A running VM cannot move to another network: `vm network` only plugs the cable back into the network the VM started on. To change the mode, use `vm config` and restart the VM.

## See also

- [Optional guest SOCKS5 server](../../../Addons/SOCKS5/README.md) for TCP connections and UDP datagrams through a NAT guest.
- [Tunnel mode](tunnel.md): guest connections through a SOCKS5 proxy
- [MAC and IP addresses](addresses.md): the saved MAC and fixed addresses
- [Port forwarding](port-forwarding.md): carry a port on the Mac into the guest
- [Names on the network](names.md): the guest's `.local` name and the Mac's name in the guest
