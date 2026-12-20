# Names on the network

This page covers two names: the guest's own `.local` name, and this Mac's `.local` name as the guest resolves it.

## The guest's name (mDNS)

Off by default. It sets the name the guest announces:

```sh
vphone-cli vm config <name> --mdns on
```

| Setting | Effect |
| --- | --- |
| `--mdns on` | The guest answers to `<vm-name>.local`. Anything but letters and digits in the VM name becomes a hyphen: `ipad_pro.13` becomes `ipad-pro-13.local`. |
| `--mdns <name>` | The guest answers to another name you pick. |
| `--mdns off` | The guest's own name comes back. |

The guest announces the name only on its own network inside `vphone-hv`, which the Mac does not join, so `<name>.local` does not resolve on the Mac. To reach a guest service from the Mac, use a [port forward](port-forwarding.md). USB tools such as `iproxy` reach the guest through the machine's own usbmuxd; see [Tunnel mode](tunnel.md#limits).

`vm rename` renames a name that `--mdns on` derived from the VM name; a name you picked by hand stays.

vphoned sets the name in the guest's network settings (`LocalHostName`) each time `vphone-hv` connects, and the guest's mDNSResponder announces it on the guest's network.

## This Mac's name in the guest

On by default. In `nat` and `tunnel` modes the guest resolves this Mac's mDNS name (`scutil --get LocalHostName`, plus `.local`) at once, to the gateway, `192.168.127.1` by default. Connections to it reach the Mac's loopback (`127.0.0.1`), the way `10.0.2.2` does in QEMU and VirtualBox.

To withdraw it:

```sh
vphone-cli vm config <name> --mac-name off
```

To see what the guest's resolver returns, and whether each address connects:

```sh
vphone-launchpad-cli guest rpc <name> network.resolve '{"host":"<Mac>.local","family":"ipv4","port":8000}'
```

### Why it is needed

Over mDNS alone, the guest cannot resolve this Mac's name: its only network is the one inside `vphone-hv`, and the Mac does not announce its name there.

vphoned registers the name with the guest's own mDNSResponder as a local record, the way an `/etc/hosts` line works: it answers an IPv4 lookup at once with that one address, without asking the network and without the answers it has cached. It does so each time `vphone-hv` connects, and again when vphoned starts, so the name is in place before apps run after a reboot. The guest's system volume is read-only, so `/etc/hosts` itself is not edited, and nothing is announced on any network. IPv6 lookups still go to mDNS.

## See also

- [Networking](overview.md)
- [MAC and IP addresses](addresses.md)
- [Tunnel mode](tunnel.md)
