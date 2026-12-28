# Tunnel mode

Use `tunnel` mode to send the guest's connections through a SOCKS5 proxy, so a tool on the Mac can observe or filter them. Otherwise it works like `nat`: the sections on what the guest sees, the limits and how it works apply to both.

## Turn it on

Stop the machine, then:

```sh
vphone-cli vm config <name> --network tunnel
```

In Launchpad, pick `tunnel` in the Network section of the machine's Settings….

## Check that it works

1. Start the machine and wait for it to finish booting.
2. Read the guest's address:

   ```sh
   vphone-launchpad-cli guest rpc <name> device.network
   ```

   `en0` should show `192.168.127.3` (or the machine's `leased_ipv4` from `vphone-cli vm network <name> --json`, such as `192.168.127.4`, when another machine is already running on the subnet). If it shows only an `fe80::` address, DHCP has not finished yet. Wait a few seconds and try again.
3. Open a page in the guest:

   ```sh
   vphone-launchpad-cli guest rpc <name> apps.open_url '{"url":"https://example.com"}'
   ```

4. On the Mac, check that the connections belong to `vphone-hv` and use the VPN's address:

   ```sh
   lsof -nP -a -i -p "$(pgrep -f 'vphone-hv.*<name>')"
   ```

## What the guest sees

| Item | Value |
| --- | --- |
| Guest address | `192.168.127.3/24` by DHCP (or the next free address on `192.168.127.0/24` when other machines are running), or the [fixed address](addresses.md#fixed-address) |
| Gateway and DNS | `192.168.127.1`, or the first address of the fixed address's subnet |
| MTU | 1500 |
| DNS | Queries to `192.168.127.1` go to the Mac's resolver |
| Other connections to the gateway | The Mac's loopback, `127.0.0.1` (TCP and UDP) |

In a proxy app the guest shows up as its own client, named after the machine, and the app's rules apply to it as to any other app.

## Intercept guest TCP through a SOCKS5 proxy

Stop the machine, then:

```sh
vphone-cli vm config <name> --intercept socks5://host:1080
```

This applies only in `tunnel` mode. Switching to `tunnel` while the VM runs picks up the current setting; switching away from `tunnel` clears saved interception settings. Otherwise it takes effect at the next start. Each guest TCP connection is opened through the proxy with a SOCKS5 CONNECT to its original destination. Traffic to the gateway still connects directly to the Mac's loopback (`127.0.0.1`) and never goes through the proxy. Direct guest-to-guest traffic to other running machines on the same subnet also stays on the local peer switch and bypasses `--intercept` (and `--intercept-udp`); add `--nat-peers off` when you want to close that path.

QUIC rides UDP, which the proxy does not carry, so a QUIC app would bypass the proxy. Add `--intercept-block-quic` to drop guest UDP to port 443, which makes those apps fall back to TCP the proxy can carry:

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-block-quic
```

`vphone-cli vm info <name>` shows the active proxy and whether QUIC blocking is on. The password is redacted there and in `vm info --json` and `vm list --json`. `--no-intercept` removes the proxy but leaves QUIC blocking on; turn it off with `--no-intercept-block-quic`.

### UDP and DNS

By default guest UDP does not use the proxy. Add `--intercept-udp` to carry it through the proxy with SOCKS5 UDP ASSOCIATE; the proxy must support that command. Guest DNS then uses the Mac's resolver unless you also give `--intercept-dns <ipv4>`, which sends DNS to that resolver through the proxy:

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-udp --intercept-dns 1.1.1.1
```

Both flags require `--intercept` in `tunnel` mode. Each guest UDP flow costs one proxy association. Interception fails closed: if the proxy refuses or cannot be reached for an association, the datagram is dropped and is never sent through a direct socket. `vphone-cli vm info <name>` shows `udp` and `dns <ip>` when active. Turn them off with `--no-intercept-udp` and `--no-intercept-dns`; `--no-intercept` also clears both.

### Credentials

A proxy that needs a username and password takes them in the URL. Do not put a literal password on the command line: it is visible to `ps` and saved in your shell history, and it is stored in plaintext in the VM manifest on disk. Read it from the environment instead, with a `${env:NAME}` token that `vphone-cli` resolves at each VM start. The single quotes keep the shell from expanding it:

```sh
vphone-cli vm config <name> --intercept 'socks5://user:${env:PROXY_PASS}@host:1080'
```

The variable is read from the environment of the process that starts the VM, so set it on `vm launch`, not on `vm config`. Fill it from the keychain rather than typing the password, which would put it in your shell history:

```sh
PROXY_PASS="$(security find-generic-password -s <item> -w)" vphone-cli vm launch <name>
```

A VM started from Launchpad gets Launchpad's environment, which does not have the variable. The token is then undefined, the intercept fails closed, and guest TCP is reset until you start the VM from a process that has the variable.

## Limits

- **IPv4 only to the internet.** The guest gets no IPv6 internet egress. IPv6 link-local (`fe80::`) and multicast frames (including mDNS `ff02::fb`) still pass directly between running machines on the same subnet unless `--nat-peers off` is set.
- **Outbound only from the Mac and LAN, apart from forwarded ports.** Nothing on the Mac or the LAN can reach the guest through this network except the ports listed under [Port forwarding](port-forwarding.md) (or a [host link](host-link.md)), while other running VMs on the same subnet reach each other directly unless `--nat-peers off` is set. USB access (`iproxy`, `ideviceinstaller`) and `vphone.sock` do not use the guest network, so they still work. The guest is on the Mac's own usbmuxd only while it is [attached to macOS](../machines/xcode-and-finder.md). Otherwise point those tools at the machine's with `USBMUXD_SOCKET_ADDRESS=UNIX:<machine folder>/vphone-usbmuxd.sock`, which `vphone-cli vm info <name>` prints while the machine runs.
- **Ping reaches the gateway only.** ICMP to the internet is not forwarded, so `ping 1.1.1.1` in the guest fails even while TCP and UDP work.
- **Throughput is limited by `vphone-hv`.** Every packet is handled in that process. Downloads and video work.

## How it works

In `nat` and `tunnel` modes the guest's network card is implemented inside `vphone-hv`. It answers DHCP, ARP and ping for the gateway, and turns each guest TCP connection and UDP flow into a normal socket on the Mac. Those sockets follow the Mac's routing table like any other app's, so a VPN that owns the Mac's default route (WireGuard, Cloudflare WARP, or a proxy app in TUN mode such as Surge or Clash) carries them. It needs no root, no new network interface and no change to the Mac's network settings.

## See also

- [Networking](overview.md)
- [MAC and IP addresses](addresses.md)
- [Port forwarding](port-forwarding.md)
