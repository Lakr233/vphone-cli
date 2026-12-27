# Bluetooth HCI transport

How a guest's bluetoothd can be given a raw-HCI transport that carries H4
over a UNIX socket in the guest, through vphoned, to a controller on USB,
serial or TCP. The host can record the traffic to a BTSnoop file. Static
analysis of the iOS 27.0.1 (24A446) `/usr/sbin/bluetoothd` from an iPhone
guest, 2026-11-24, and live results from 2026-11-25. Addresses are unslid
VM addresses for the indicated build. The separate SCO analysis uses iOS
26.6.2 (23G90). Applies to iPhone guests on iOS 26 and later.

## Chipset site

In a virtual machine, bluetoothd constructs its chipset object with chipset
6000. With chipset 0, `initCoreStack` registers no callback table, but it
still creates the three BTVirtual transports: type 2 (command/event), type 3
(ACL) and type 5 (LMP). The patch changes the one `movz` that loads 6000.

Five consecutive instructions identify the site:

1. `mov xR, x0`, R not 0
2. `mov w1, #0x1770` (patched: `mov w1, #0`)
3. `bl T`
4. `adrp xA, ...`
5. `str xR, [xA, #imm]`

`T` is also called after `mov w1, #0xbb8`, the chipset-3000 construction of the
same constructor. On 24A446 the only match is VM `0x10050a1a0`
(`aa0003f5 5282ee01 97fe6c3a 90003988 f903bd15`); the word is instruction 2, at
file offset `0x50a1a4` (`01ee8252` stock, `01008052` patched).

## The five callbacks

`BTVirtualTransportRegisterCBs` stores five function pointers into five
consecutive 8-byte slots, in this order. On 24A446 the slots start at
`0x100c38328`. All return `int`, 1 for success.

| Slot | Callback | Notes |
| --- | --- | --- |
| 0 | `void cfgInit(void *cfg)` | Nothing to do |
| 1 | `int create(void *cfg, void **handle)` | Called once per transport, with the `cfg` block below |
| 2 | `int destroy(void **handle)` | Frees the transport |
| 3 | `int write(void *handle, uint8_t *buffer, unsigned length, unsigned *written, int timeout, void (*completion)(void *))` | Sets `*written`, calls the write-done block and `completion(buffer)` |
| 4 | `int isValid(void *handle)` | 1 for a transport `create` returned |

`cfg` block offsets:

| Offset | Field |
| --- | --- |
| `0x00` | `int type` (2 command/event, 3 ACL, 5 LMP) |
| `0x10` | status block |
| `0x30` | read block, `void (^)(int status, void *buffer, unsigned length)` |
| `0x38` | write-done block, same signature |

Buffers carry no H4 indicator. A command buffer is opcode (2 bytes),
parameter length (1), parameters. An ACL buffer is handle (2), length (2),
data. A buffer given to the read block is freed by bluetoothd. Returning 0 from
`write` for type 5 makes bluetoothd trap, so LMP writes are dropped with
success.

Delivering to bluetoothd is done under its own stack lock: lock, `readBlock(0,
copy, n)`, unlock.

## Locating the slots and the lock

Nothing is addressed by a fixed offset. The shim finds each site by
instruction shape in `__TEXT,__text` and `__TEXT,__cstring`, and does nothing
unless every step matches exactly once.

1. The cstring `BTVirtualTransportRegisterCBs\n` (24A446: `0x100a370a5`;
   24A94425: `0x100a24da5`; 23G90: `0x100984385`).
2. The `adrp`/`add` pair that resolves to it; walk back at most 8 words to a
   `pacibsp`, `pacibsppc` (`0xdac1a7fe`), or `pacnbibsppc` (`0xdac187fe`)
   prologue. That is RegisterCBs (24A446: `0x1003c42a0`; 24A94425:
   `0x1003bcf40`; 23G90: `0x1002ef7ac`).
3. In its first 64 words, `adrp xA; str xR, [xA, #off]` pairs with five targets
   `S, S+8, ... S+32`. `S` is the slots address (24A446: `0x100c38328`;
   24A94425: `0x100c30328`; 23G90: `0x100b56960`).
4. Unlock: a function starting with one of those prologues whose first 8 words
   (before any subsequent prologue) start the run `adrp xA; ldr wB, [xA, #c];
   subs wB, wB, #1; str wB, [xA, #c]; b.eq; adrp x0; add x0, x0, #m`. This gives
   the counter and the mutex (24A446: `0x100010fe8`; 24A94425: `0x100010f84`).
5. Lock: a function starting with one of those prologues with `adrp x0; add x0,
   x0, #m; bl; adrp xA; ldr wB, [xA, #c]; add wB, wB, #1; str wB, [xA, #c]`,
   with the same counter and mutex (24A446: `0x100003a30`; 24A94425:
   `0x100003a30`).

On iOS 26 builds where the counter-based matchers do not match, a fallback runs
directly against `pthread_mutex_lock` / `pthread_mutex_unlock` without a
counter:

- Unlock: `bl; mov xR, x0` (R != 0); `adrp x0; add x0, x0, #m; bl
  <pthread_mutex_unlock>; cbz wR` (23G90: `0x10000bac0`, unlock call stub
  `0x10086c5e4`).
- Lock: `adrp x0; add x0, x0, #m; bl <pthread_mutex_lock>; bl` with the same
  mutex `m` (23G90: `0x100003930`, lock call stub `0x10086c5c4`).

24A446 (`arm64e`) results: slots `0x100c38328`, lock `0x100003a30`, unlock
`0x100010fe8`, mutex `0x100c25bf8`, counter `0x100c25c38`, lock call
`0x10090b990`.
24A94425 (`arm64e.x1`) results: slots `0x100c30328`, lock `0x100003a30`, unlock
`0x100010f84`, mutex `0x100c1dbf8`, counter `0x100c1dc38`, lock call
`0x1008f9684`.
23G90 (`arm64e`, iOS 26.6.2) results: slots `0x100b56960`, lock `0x100003930`,
unlock `0x10000bac0`, mutex `0x100b46150`, lock call `0x10086c5c4`, unlock call
`0x10086c5e4`. Accepting `pacibsppc`
and `pacnbibsppc` is required both on native X1 hosts and on non-X1 hosts where
`libvphonebthci.dylib`'s constructor inspects `bluetoothd`'s `__TEXT,__text`
before lazy X1 exception lowering executes any of those three functions. Before
installing callbacks, `libvphonebthci.dylib` decodes the matched call stubs
(`__TEXT,__auth_stubs` or `__TEXT,__stubs` to their GOT slot) and verifies
they resolve to `pthread_mutex_lock` (and `pthread_mutex_unlock` on the iOS 26
path), staying inert on unexpected builds. The lock and unlock pointers are
called as function pointers, so they are signed with a zero discriminator
before use.

## Experimental SCO over H4 TCP

H4 type `0x03` means synchronous audio. Transport instance 3 in the five
callbacks above carries ACL. The stock `BTVirtual_send` accepts HCI types 1
and 2 and returns 101 for type 3 before calling the write callback. The shim
therefore installs a separate send callback in the virtual transport table.
If any SCO check fails, it leaves that table untouched, keeps the original
five callbacks and consumes inbound SCO frames without delivering them.

### Locating the SCO sites

`VPhoneBTHCILocateSCO` requires one NUL-terminated copy of each anchor in
`__TEXT,__cstring` and one same-register `adrp`/`add` reference in
`__TEXT,__text`. It uses the prologues listed above.

1. From `BTVirtual transport send packet type: 0x%x\n` walk back at most 24
   words to `BTVirtual_send`.
2. In the first 80 words of that function, before the next prologue, find
   one `cbz wN; add x0, xA, xB; bl target` sequence. Also accept
   `addpt x0, xA, xB` in place of `add`. The 26B131 `arm64e.x1` slice uses
   `addpt x0, x22, x25` (`0x9a1922c0`) at `0x10026d82c`. The call target
   must be the function starting at most 48 words before the reference to
   `OI_HciIfc_CopyPayload: OI_HCIIfc_Send_Req not in progress`.
3. After `HCI Transport is set to virtual\n` find exactly one
   `adrp xA; add xA, xA, #off; str xA, [xB, #imm]` within the 16-word
   window. Stop at an unconditional `b` or a new prologue. On 23G90 the
   branch at `0x100297bfc` skips the adjacent PCIe transport case, which
   also stores a table at `0x100297c18`.
4. Locate `handle_read` within 24 words before the reference to
   `BTVirtual handle_read type %u, status 0x%x, size %d\n`. The later
   reference to `BTVirtual handle_read OI_HCIIfc_DataReceived\n` must
   resolve back to that same prologue within 80 words.
5. At runtime require an 8-byte aligned table with at least `0x38` bytes
   inside `__DATA,__data`. Strip the function pointer at `+0x30` and
   compare it with the slid send address first. Only then read the name
   pointer at `+0x08`, check that all five bytes are in `__TEXT,__cstring`
   and compare them with `VIRT\0`. Save the original send pointer and
   replace only that slot. Its fixup uses IA with discriminator zero.

| Binary (unslid) | VIRT table | `BTVirtual_send` | `OI_HciIfc_CopyPayload` | `handle_read` | `OI_HCI_Send` | First chunk `orr` |
| --- | --- | --- | --- | --- | --- | --- |
| iOS 26.6.2 23G90 (arm64e) | `0x100b3f7f0` | `0x1002ef888` | `0x10001f524` | `0x1002efd14` | `0x10001fc3c` | `0x1002598b8` |
| macOS 27.2.1 26B131 (arm64e) | `0x100ba7d70` | `0x100271de4` | `0x100193210` | `0x1002720a0` | `0x1001930f4` | `0x1001ad8b4` |
| macOS 27.2.1 26B131 (arm64e.x1) | `0x100b9bd70` | `0x10026d750` | `0x10018fcf0` | `0x10026da00` | `0x10018fbe0` | `0x1001a9d5c` |

The iOS rows in the earlier callback section and the SCO results have
different coverage. The SCO locator was run on the complete `/usr/sbin/bluetoothd`
from a restored 23G90 guest system volume (SHA-256
`a2a6065394e66cb91d637d6a480e1e07d8d3ed92f558ebbc4279bf8556517941`)
and on both macOS slices. The macOS results are static cross-checks only.
The 23G90 word fixture includes both transport cases and tests the X1
`addpt` substitution. The SCO sites in the iOS 27 binaries (`24A446` and
`24A94425`) and live calls on iOS 27 remain unverified.

### Private ABI and ownership

- `int BTVirtual_send(uint32_t type, uint32_t hdrWord0, uint32_t payloadLen)`
  receives the first header word separately from the byte count. For types
  other than 3 the shim delegates all arguments and the result to the saved
  function. For type 3 it accepts 1–255 payload bytes, returning `0x271` on
  a complete write or 101 on rejection.
- Both builds compare the length with `0x100`. The long SCO path halves
  the length, checks for `0xb4` bytes per half and executes
  `orr w1, w8, #0x4000` before the first `OI_HCI_Send(3, ...)`. After
  `0x271` it reloads the unmarked handle for the second call. Each call
  produces its own H4 frame with little-endian `hdrWord0 & 0x0fff` and
  one length byte. This TX mask does not apply to RX.
- `void OI_HciIfc_CopyPayload(uint8_t *dst)` copies the pending request's
  byte count from bluetoothd's current payload. Call it synchronously inside
  send, while that request is valid. The shim owns the stack packet, passes
  `packet + 4` as the destination and retains no pointer to the request.
  SCO never enters the boot queue. A busy writer, pending boot traffic,
  disconnect or insufficient space drops that packet. iOS `bluetoothd`'s
  sandbox denies `poll(2)` with `EPERM`. Under `vphoneLock`, SCO TX sets
  `SO_SNDTIMEO` to `1 us` to bound a single `write(2)`, then restores
  `1 s`. Toggling `O_NONBLOCK` would also affect `vphoneReadPacket`.
  On Darwin `AF_UNIX`, SCO frames (at most 259 B) fit within `SO_SNDLOWAT`
  (2048 B), so under backpressure they write in full or return `EAGAIN`.
  Any positive short write shuts down the stream so a committed H4 prefix
  cannot corrupt subsequent frames.
- `void handle_read(uint32_t type, uint32_t status, uint8_t *buf, unsigned length)`
  takes ownership on the successful RX path. Under the stack lock, call
  `handle_read(3, 0, buf, 3 + payloadLen)` with a heap copy of the three-byte
  SCO header and payload, omitting the H4 indicator. Preserve the controller's
  `Packet_Status_Flag` even for a zero-length payload. On 23G90 the normal
  delivery call at `0x1002efe18` returns to a branch to the free path at
  `0x1002efda4`. The shim frees only undelivered buffers, including truncated
  packets, and starts the next connection at a fresh H4 indicator.

## USB transport

The host gives the guest a real controller: a USB Bluetooth dongle of class
`e0/01/01` (wireless controller, RF, Bluetooth), one per virtual machine.
`vphone-vm` opens it with a plain IOUSBHost open (no options), never the
capture or seize options, so a dongle macOS or another virtual machine holds
is reported as claimed and left alone. On the dongle's interface 0:

| H4 indicator | Direction | USB path |
| --- | --- | --- |
| `01` command | to the controller | Control request, `bmRequestType` `0x20`, `bRequest` 0 |
| `04` event | from the controller | Interrupt IN endpoint |
| `02` ACL | both | Bulk IN and bulk OUT endpoints |

USB transfers carry no H4 indicator; the host strips it going out and rebuilds
whole packets from the event and ACL transfers coming in. This backend opens
no isochronous endpoint. It discards SCO, logging once per guest stream.
A2DP music is ACL traffic and does pass. It played
on a Soundcore Life Q20 through both the CSR8510 and the Actions dongle. The
headset microphone (Voice Memos on the Actions dongle) did not work.

## The 0x2087 answer

During startup bluetoothd sends LE Read All Local Supported Features (0x2087)
and asserts at `hcicmdapi.c:714` when the reply is short. Standard USB dongles
do not implement 0x2087. The host therefore sends LE Read Local Supported
Features (0x2003) in its place and answers bluetoothd with a 0x2087 Command
Complete built from that reply: status, Max_Page 0, the dongle's 8 feature
bytes, then zeros to 248 feature bytes. A non-zero status is copied with zero
features. Every other command, event and ACL packet passes through unchanged.

## Channel

The shim listens on the UNIX socket `/private/var/mobile/vphone-bthci.sock`
(mode 0600) inside bluetoothd. vphoned, which runs as root, connects to it
when the host opens vphoned's dedicated `/v1/bluetooth-hci` WebSocket route
over vsock 1339. The route takes no path parameter: the socket path is fixed
in vphoned, and `/v1/bluetooth-hci/x` or a `path` query is refused. Without an
upgrade the route answers `426`. When nothing is listening, vphoned accepts
the upgrade and closes the WebSocket with code 1011.

Binary frames carry H4 commands (`01`) from the guest, events (`04`) to the
guest, and ACL (`02`) and experimental SCO (`03`) in both directions.

An earlier design used a TCP listener on the guest's loopback interface,
relayed by vphoned's generic port tunnel. It was dropped for two reasons: any guest process,
including an app, can connect to a loopback port, and `LOCAL_PEERCRED` on a
TCP socket succeeds with a garbage uid, so the listener cannot tell who
connected.

## Controller identity

On an iPhone14,5 guest running 24A446, bluetoothd reported the ESP32 as
the active controller while AudioDeviceManager used the VM address. During
two AirPods 4 pairing attempts, accessoryd accepted the certificate chain
but reported `SecKeyVerifySignature` error −67808. Offline verification
of both original signatures succeeded when the last six bytes of each
verification input contained the controller address. The radio had sent
and received the complete exchange.

The host observes a successful H4 Read BD_ADDR Command Complete (opcode
`0x1009`) from either backend. It forwards the original event unchanged.
The address is public and stable across LE privacy rotations. The six
octets on the wire are in reverse order relative to the device tree.

With `system-bluetoothd-exp-hci_transport` installed, the VM downloads the
unique Preboot tree through vphoned. Its sibling CLI checks the selection
and edits a private copy. The two addresses must be the known SysCfg
placeholders or match the host's marker. Only a changed tree is uploaded,
using vphoned's atomic file transfer. The update preserves the IMG4 manifest,
the ECID, the network adapter and Wi-Fi identity. A boot without a controller
restores the original placeholders on a marked tree.

iBoot has already published the tree by the time the controller answers.
Restart once after the first synchronization or a change of controller
before pairing accessories. The GUI offers a restart and headless boots
log it. Subsequent boots with the same controller leave the file alone.
Existing pairing results can be cached, so a new verification may require
forgetting and pairing the accessory again.

In a live test on 2026-12-15, the first boot with the serial ESP32 updated
the two fields. After a cold start, AudioDeviceManager reported the same
local address as bluetoothd's powered-on controller. The host found no
change to make. A CoreBluetooth client in the guest verified 64 GATT
write/read exchanges across two connections to a Mac peripheral. The
existing AirPods pairing was left in place, so the guest did not perform
a fresh accessory verification during this test.

## TCP H4 transport

`--bluetooth-tcp <host:port>` connects the host HCI server to a transparent
H4-over-TCP Bluetooth controller instead of a USB dongle or serial controller.
The option accepts IPv4, ASCII hostname, and bracketed IPv6 addresses (with an
optional zone ID) paired with a nonzero TCP port (for example `127.0.0.1:6402`
or `[::1]:6402`), requires hardware Bluetooth, and is mutually exclusive with
`--bluetooth-serial` and `--dfu`.

`VPhoneTCPHCIBackend` (`VPhoneExecutable/VPhoneVirtualization/UI/HostDevices/`)
forwards H4 packets verbatim using `Network.framework` with `TCP_NODELAY`
enabled, `VPhoneH4Framer`, and a 64 KiB outbound write limit
(`VPhoneHCIWriteBuffer.limit`). `start` waits for `NWConnection` to reach
`.ready` (with a 5-second TCP connect timeout, cancelled by `stop()` or
`close()`) before `/v1/bluetooth-hci` is upgraded, so `bluetoothd`'s initial
`HCI Reset` stays queued when the peer is unreachable; local-accepting tunnels
such as `ssh -L` still reach `.ready` before discovering an unreachable remote
endpoint. It keeps an established TCP socket and framer open across `stop()` so
guest stream reconnects reuse the controller, and releases them on `close()`. Controller compatibility handling stays centralized in
`VPhoneHCIPacketStage`; controller-specific workarounds (such as RootCanal
quirks) are intentionally outside this transport.

Experimental bidirectional SCO (`0x03`) has been validated only with
`--bluetooth-tcp` and a compatible simulated controller on the same Mac.
TCP H4 has not been tested with a real controller. RootCanal needs an adapter.
`VPhoneSerialHCIBackend` shares the H4 framer, but SCO over
`--bluetooth-serial` is untested. USB discards SCO on the host.
ISO (`0x05`) still closes the stream. SCO has no flow control, so a prolonged
downstream stall can fill the 64 KiB host write buffer
(`VPhoneHCIWriteBuffer.limit`) and close the HCI stream.

H4-over-TCP is plaintext and can carry pairing keys, decrypted ACL data and
call audio. Use a trusted network or tunnel for non-loopback endpoints.

## Capture

When capture is on, the host records every packet at the guest edge to
`bluetooth-hci.btsnoop` in the machine directory, as BTSnoop version 1 with
datalink 1002 (HCI UART), so Wireshark opens it. The file is created afresh
with mode 0600 and given to the invoking user. The internal 0x2003 exchange is
not recorded. The capture shows what bluetoothd sent and received and may
contain call audio, even when the backend discards outgoing SCO.

## Sandbox

bluetoothd runs as uid 501 under its `BTServer` sandbox profile, which denies
`socket(AF_VSOCK)`. It can bind `AF_UNIX` sockets under `/var/mobile` (also
`/tmp` and `/var/mobile/Library`) and gets `EACCES` in `/var/run`, `/var/db`,
`/var/root` and `/usr/lib`. Abstract socket names are unsupported.

## Peer check

On every accept the shim reads the peer's credentials with
`getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, ...)` and keeps the connection only
when the uid is 0. Any other peer is closed and logged as `rejected peer uid`.
On a live guest vphoned passed the check: the shim logged `client connected`
and `client disconnected` and no `peer check failed:` or `rejected peer uid`
line.

## Guest-local exposure

Only root, in practice vphoned, can reach the socket. App sandboxes are denied
by the platform profile before the shim sees a connection. Other root
processes can still connect, which adds nothing: a root process can already
read and write bluetoothd's memory. The host side reads all HCI commands and
ACL and SCO data, including pairing keys, encryption keys and potential
call audio. With the USB and serial
backends, nothing is exposed to the network. With `--bluetooth-tcp`, the host
connects over plaintext TCP to the configured endpoint, so non-loopback targets
should only be used over a trusted network or tunnel.

## Live results

On a 24A446 guest with the patch and the shim installed:

- The shim logged `callbacks installed` and
  `listening on /private/var/mobile/vphone-bthci.sock`, with no `bind failed:`
  or `inert:` line, and the guest had no `Sandbox: bluetoothd` deny line.
  `/private/var/mobile/vphone-bthci.sock` was listed with mode 600.
- The `/v1/bluetooth-hci` upgrade returned `101`. The first frame after the
  head was bluetoothd's queued HCI Reset (`01 03 0c 00`).
- `/v1/bluetooth-hci/x` returned `400`, a `path` query was not upgraded, and a
  plain request with no upgrade returned `426`.
- With the patch off, the route upgraded and closed with code 1011.
- A container-sandboxed test app's `connect` to the socket failed with
  `EPERM` (`-1`, errno 1), and the shim logged no connection.
- Installing the shim restarted bluetoothd: the old pid was in
  `restarted_pids`, and a new bluetoothd pid came up within a second.

### CSR8510 A10 (Bluetooth 4.0)

With a CSR8510 A10 (`0a12:0001`, HCI version 6, no serial number) on the Mac:

- A Chromium browser (Edge, Burp's browser) keeps an
  `AppleUSBHostDeviceUserClient` directly under every USB device. With it held,
  a plain IOUSBHost open, `configure(1)`, both interfaces, all pipes and an HCI
  Reset still succeed. A plain open sets `UsbExclusiveOwner` on the device and
  both interfaces and adds an `AppleUSBHostFrameworkInterfaceClient` under each
  interface; a second open from another process then fails with `0xe00002c5`.
- bluetoothd's startup commands, in order: `0c03 1001 1002 1009 1003 1004 2003
  0c01 2001 0c56 0c6d 2002 201c 200f 1005 0c33 0c31`.
- The controller rejects LE Set Event Mask (0x2001) with `7ffa863ffffb8f80`
  with status `0x12` (Invalid HCI Command Parameters), the only non-zero
  status in the capture. bluetoothd then logs `HCI initialization failed` and
  restarts (reason 108). With the mask clamped to `1f00000000000000`, the
  controller accepts it.
- After that, bluetoothd stops at Write Default Erroneous Data Reporting
  (0x0c5b) without sending it: `OI_HCICMD_WriteDefaultErroneousDataReporting
  (status=628)`, then `HCI initialization failed` and a restart. The CSR's Read
  Local Supported Commands reply has octet 18 = `0x83`, so bits 2 and 3 (Read
  and Write Default Erroneous Data Reporting) are clear. bluetoothd requires
  that command, so its stack does not start on this controller.
- With the mask clamped and 0x0c5b answered, a capture of 280 Command Complete
  records over several guest connections (first boot, a bluetoothd kill, a
  reboot) holds no Command Complete or Command Status record with a non-zero
  status. The list of commands the controller rejects is empty, so no other
  command needs a translation on this controller. The stack reached
  `STACK_READY/StackStarted` and `Done starting up stack` after each restart,
  with no `hcicmdapi.c` assertion.

#### Registry before and after launch

`ioreg -r -c IOUSBHostDevice -l -w0` with the dongle idle on the Mac:

- Device: `idVendor` 2578 (0x0a12), `idProduct` 1, no `USB Serial Number`
  (`iSerialNumber` 0), `locationID` 34676736 (0x02112000), `bcdDevice` 34961,
  `USBSpeed` 1 (12 Mb/s). Device class triple 224/1/1 (0xe0/0x01/0x01).
- Two `IOUSBHostInterface` children, both class triple 224/1/1: interface 0
  (3 endpoints) and interface 1 (2 endpoints).
- Children of the device: the Edge `AppleUSBHostDeviceUserClient`
  (`IOUserClientCreator` = `pid <Edge>, Microsoft Edge`), the two interfaces.
  No `UsbExclusiveOwner` on the device or the interfaces, and no macOS Bluetooth
  driver (`IOBluetoothHostControllerUSBTransport` or any other) attached.
- The same dump 60 s later is identical: macOS did not take the dongle.
- After `sudo pkill -x bluetoothd` on the Mac, the respawned macOS bluetoothd
  takes the dongle: `UsbExclusiveOwner` = `pid <bluetoothd>, bluetoothd` on the
  device, and bluetoothd `AppleUSBHostDeviceUserClient` and
  `AppleUSBHostInterfaceUserClient` children on the device and both interfaces.
  No kernel driver class is attached: the hold is a user-space open. It still
  held it a minute later. The owner rules report such
  a dongle claimed by `pid <bluetoothd>, bluetoothd`.
- With a guest running on it: `UsbExclusiveOwner` = `pid <vphone-vm>, vphone-vm`
  on the device and interface 0, plus `AppleUSBHostFrameworkDeviceClient` and
  `AppleUSBHostFrameworkInterfaceClient` children created by vphone-vm. The
  Edge user client stays and does not block the open. Interface 1 is not claimed
  by a client of its own.

### Actions BT 5.3 dongle

With an Actions dongle (`10d7:b012`, HCI version `0x0c`, serial `ACTIONS1234`;
sold as the UGREEN USB Bluetooth 5.3 Adapter, Amazon B0CZD94YFR; Read Local
Version: HCI revision `0x0201`, LMP 5.3, manufacturer ID `0x03e0`) on the Mac
and the CSR8510 held by another guest:

- Its Read Local Supported Commands reply has octet 10 = `0xfc`, octet 18 =
  `0x8f` and octet 22 = `0x00`. 0x0c5b is supported (octet 18 bits 2 and 3 set),
  but Set Event Mask Page 2 (0x0c63, octet 22 bit 2) is clear, the same kind of
  gap as the CSR's 0x0c5b: bluetoothd refuses the command itself and its stack
  does not start. Answering 0x0c63 and advertising its bit fixes that.
- Octet 10 bit 5 claims Set Controller To Host Flow Control (0x0c31), but the
  controller answers it with Command Status `01` (Unknown HCI Command).
  bluetoothd logs `initCmdHostFlowControlCB failed` and its HCI initialisation
  stops. Rewriting that Command Status into Command Complete success lets the
  stack start: `Done starting up stack`, `STACK_READY/StackStarted`, no
  `HCI initialization failed`.
- The controller also rejects Write Voice Setting (0x0c26, parameter `60 00`)
  with Command Status `01`. bluetoothd logs
  `Write_Voice_Setting, ignoring error (status=701)` and carries on, so that
  rejection is passed through unchanged.
- bluetoothd's startup commands, in order: `0c03 1001 1002 1009 1003 1004 2003
  0c01 0c63 2001 0c56 0c6d 2002 202f 2031 2024 201c 200f 1005 0c33 0c31 0c5b
  080f 0c16 0c18 0c1c 0c1e 0c26 ...`. 0x2087 is not sent.
- With 0x0c63 answered and 0x0c31 tolerated, the only non-zero statuses in the
  capture are the two 0x0c26 rejections.

## Verification

The chipset site, five callback slots and stack lock results were read
from the 24A446 (`arm64e`) and 24A94425 (`arm64e.x1`) binaries. The sandbox,
channel and peer-check results were observed on a live 24A446 guest; on a live
`iPhone19,4` 27.1 (`24A94425`, `arm64e.x1`) guest with a `CSR8510 A10`
(`0a12:0001`) dongle, `/private/var/mobile/vphone-bthci.sock` came up with mode
`0600`, `bluetoothd` stayed up with 0 crashes, `device.info` answered without
blocking, Settings › Bluetooth discovered nearby BLE and Classic BR/EDR
devices, and `bluetooth-hci.btsnoop` captured 5,396 packets (153 TX commands,
5,243 RX events; 144 Command Complete and 9 Command Status records, 0 non-zero
statuses; 5,082 LE Advertising Reports and 1 Inquiry Result).
