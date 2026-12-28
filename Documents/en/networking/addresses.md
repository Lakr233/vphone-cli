# MAC and IP addresses

This page covers the guest's saved MAC address and giving a guest a fixed IPv4 address.

## MAC address

The first launch gives the guest's network card a random, locally administered MAC address and saves it in `config.plist`, the way it saves the machine identifier. The guest then keeps one identity, and one DHCP lease, across launches.

To set or replace it:

```sh
vphone-cli vm config <name> --mac 02:11:22:33:44:55
vphone-cli vm config <name> --mac random   # a new one now
vphone-cli vm config <name> --mac auto     # a new one at the next launch
```

A cloned machine keeps the MAC of the original, like its machine identifier. Before running both at once, either clone with `vm clone --new-identity`, which gives the copy a new identity and MAC, or give the copy a new MAC. `--new-identity` also clears the copy's fixed address, port forwards, [host link](host-link.md) and mDNS name.

## Fixed address

`--ip` gives the guest a fixed IPv4 address. Without a prefix, `/24` is assumed. `--gateway` and `--dns` are optional; `auto` returns them to the default. `--ip dhcp` removes the fixed address.

```sh
vphone-cli vm config <name> --ip 192.168.70.10
vphone-cli vm config <name> --network tunnel --ip 10.20.0.5/16 --dns 1.1.1.1
vphone-cli vm config <name> --ip dhcp
```

In `nat` and `tunnel` modes the address can be on any private subnet (`10.0.0.0/8`, `172.16.0.0/12` or `192.168.0.0/16`). The network's own DHCP hands it out. The gateway, which is also the DNS resolver, is the subnet's first address unless `--gateway` names another. Without a fixed address, the first running machine on `192.168.127.0/24` gets `192.168.127.3/24`, and additional machines started at the same time get the next free addresses (`192.168.127.4/24`, `192.168.127.5/24`, …), released automatically when each machine stops; see [What the guest sees](tunnel.md#what-the-guest-sees).

## See also

- [Networking](overview.md)
- [Port forwarding](port-forwarding.md)
- [Tunnel mode](tunnel.md)
