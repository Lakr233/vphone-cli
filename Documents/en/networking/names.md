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

The guest announces the name on its userspace network inside `vphone-hv`: other running machines on the same subnet resolve `<name>.local` over mDNS directly (unless `--nat-peers off` is set), while the Mac itself does not join that network, so `<name>.local` does not resolve on the Mac. To reach a guest service from the Mac, use a [port forward](port-forwarding.md). USB tools such as `iproxy` reach the guest through the machine's own usbmuxd; see [Tunnel mode](tunnel.md#limits).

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

The Mac does not announce its name on the guest's network, so the guest cannot resolve it over mDNS alone. vphoned registers the name with the guest's own mDNSResponder as a local record, the way an `/etc/hosts` line works. Nothing is announced on any network, and `/etc/hosts` is not edited. IPv6 lookups still go to mDNS.

## See also

- [Networking](overview.md)
- [MAC and IP addresses](addresses.md)
- [Tunnel mode](tunnel.md)
