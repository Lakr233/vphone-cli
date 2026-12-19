# Names on the network

This page covers two names: the guest's own `.local` name, which lets the Mac reach it by name, and this Mac's `.local` name as the guest resolves it.

## The guest's name (mDNS)

Off by default. Turn it on and reach the guest by name:

```sh
vphone-cli vm config <name> --mdns on
ping <vm-name>.local
```

| Setting | Effect |
| --- | --- |
| `--mdns on` | The guest answers to `<vm-name>.local`. Anything but letters and digits in the VM name becomes a hyphen: `ipad_pro.13` becomes `ipad-pro-13.local`. |
| `--mdns <name>` | The guest answers to another name you pick. |
| `--mdns off` | The guest's own name comes back. |

The name works in every mode, `none` included. `<name>.local` resolves to the guest's USB link address, on the Mac only.

Besides its network card, a guest has the network link that a USB-connected iPhone gives the Mac. It shows up on the Mac as an `en` interface with a `169.254` address. That address is link-local, but the Mac reaches the guest on it directly, so a connection to `<name>.local` reaches a guest service without a port forward.

Things to know:

- If another device already uses the name, mDNS renames the guest (`name-2`).
- `vm rename` renames a name that `--mdns on` derived from the VM name; a name you picked by hand stays.
- A VM stopped with `vm stop` or by closing its window cannot withdraw its announcement. The Mac's resolver keeps returning the old address until the cached record expires, which for a host address is 75 minutes (TTL 4500 s).

vphoned sets the name in the guest's network settings (`LocalHostName`) each time `vphone-hv` connects, and the guest's mDNSResponder announces it on every link it has.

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

Over mDNS alone, an IPv4 lookup of the Mac's name in the guest could fail. The guest also hears the Mac on the USB link, where the Mac has no IPv4 address and answers "no such record". Whichever link answered first decided the lookup, so an app that wanted an IPv4 address got an error until a real answer had been cached from another link. A lookup also listed the Mac's `169.254` address on the USB link first; iOS routes `169.254.0.0/16` through its primary interface, so a plain socket connecting to that address could leave through `en0`, where nothing answers, and wait out its timeout.

vphoned registers the name with the guest's own mDNSResponder as a local record, the way an `/etc/hosts` line works: it answers an IPv4 lookup at once with that one address, without asking the network and without the answers it has cached. It does so each time `vphone-hv` connects, and again when vphoned starts, so the name is in place before apps run after a reboot. The guest's system volume is read-only, so `/etc/hosts` itself is not edited, and nothing is announced on any network. IPv6 lookups still go to mDNS.

## See also

- [Networking](overview.md)
- [MAC and IP addresses](addresses.md)
- [Tunnel mode](tunnel.md)
