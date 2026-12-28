[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# HTTP and WebSocket contract

JSON resource routes cover device state, apps, input, location, Developer Mode, low power
mode, time zone, clipboard, file listing, and keychain. `GET/PUT
/v1/files/content?path=<absolute-guest-path>` transfer bytes with
`application/octet-stream`; upload writes to a temporary file in the same
directory then renames it after all chunks have been written. JSON bodies
have a 1 MiB limit. Binary transfers stream without loading the entire file
into memory.

`GET /v1/device` includes `jailbreak.layout`, `jailbreak.jbroot`, and
`jailbreak.source`. The layout is `roothide`, `rootless`, or `rootful` when
detected. If there is no bootstrap and `/` is read-only, both `layout` and
`jbroot` are JSON `null`; `/` alone is not evidence of a rootful bootstrap.
The daemon first reports the bootstrap it installed itself, from its
completion record (`source` is `vphoned bootstrap`). The later probes look
for a jailbreak's own traces, and a RootHide root vphoned made has none: a
system-installed vphoned has no `.jbroot` link or libroot library beside it,
and vphone's SystemHook exports no `get_jbroot`. It then checks a loaded
RootHide `systemhook.dylib` export, icli's own detection and `/var/jb`. All
of this runs at request time so a bootstrap created after daemon startup can
be reported.

For raw guest TCP ports, upgrade `GET /v1/ports/<port>` to WebSocket. Each
binary WebSocket message carries an unmodified chunk of the TCP byte stream
in one direction; the server connects only to `127.0.0.1:<port>` inside the
guest. Ports 1 through 65535 are accepted. Ping/pong and close frames retain
normal WebSocket behavior; text frames close the tunnel. A failed guest
connection closes the WebSocket with code 1011. Each tunnel has its own guest
TCP connection and closes it when the WebSocket closes. For example, with
`--api-listen 127.0.0.1:8765`, `ws://127.0.0.1:8765/v1/ports/22?token=<token>`
carries the guest SSH byte stream. An SSH client still needs a local TCP-to-WebSocket
bridge; SSH cannot use a WebSocket URL directly.
WebSocket fragmentation is reassembled before forwarding. On disconnect, the
guest tunnel and the host TCP-to-VSOCK proxy let their final queued write
finish before closing the opposite socket, with a five-second drain limit.

`GET /v1/bluetooth-hci`, upgraded to WebSocket, is a tunnel to vphone's
Bluetooth HCI shim socket inside the guest (`/private/var/mobile/vphone-bthci.sock`,
served by bluetoothd when the hardware Bluetooth transport patch is live). It
follows the same frame rules as `/v1/ports/<port>`, and closes with code 1011
when no shim listens. The path must match exactly; the caller cannot choose
another socket. Without an upgrade it answers 426.

## Connection failure behavior

A dropped HTTP or WebSocket connection closes only that request channel. The
guest launchd plist starts a small vphoned proxy. It uses `posix_spawn` to
start the same signed executable with `--io`, then waits for and reaps that
worker. The worker owns VSOCK 1338 and 1339 and all API state. The proxy
restarts an unexpectedly exited worker after a fixed one-second pause, for
as long as it runs, and forwards shutdown to it. The previous exponential
backoff kept a 26.4 guest's API down until about 24 s after launchd started
the proxy: early-boot workers exited, and the proxy waited 1, 2, 4 and 8 s
between them. The proxy logs each worker exit with its status or signal to
`/var/log/vphoned.log`, which the plist names as stdout and stderr. The plist
also sets `ThrottleInterval` to 1 so launchd restarts the proxy itself one
second after it exits, not the default ten, and `ProcessType` to `App`, for
the priority described below. A pipe
makes the worker exit if launchd kills the proxy, so the old worker cannot
retain the ports after launchd starts a replacement. The worker writes
`vphoned: the proxy is gone; worker exiting` to the log as it goes.

Both processes start as apps, the proxy through `ProcessType`, the worker
through `posix_spawnattr_setprocesstype_np`. XNU gives the main thread of an app
user-interactive QoS before its first instruction, and that of a daemon, also an
`Interactive` one, none (`task_compute_main_thread_qos`). At boot iOS starts about
150 processes within three seconds, and every CPU of the guest is taken. A
process of ordinary priority then waits for most of the time that it takes to
start, already in dyld, before it could raise its own priority. A `nice` value of
-20 did not help. Once the worker listens, its main thread goes back to the
default QoS.

Measured on an M6 with an iPhone17,3 guest (iOS 27.3, cloudOS 27.2, 6 CPUs), eight
starts each, from the start of `vphone-hv` to the first answer of `/v1/health`:

| Disk reads of the VM | Both as daemons | Both as apps |
|---|---|---|
| one at a time | 2.64 s (2.60 to 2.68) | 2.61 s (2.55 to 2.85) |
| side by side | 5.48 s (4.82 to 6.12) | 2.10 s (2.06 to 2.13) |

With slow disk reads the guest's CPUs often wait, and vphoned finds a free one.
With fast ones they are all taken from the first second on. In a start measured
from inside, on an iPad16,1 guest (iPadOS 27.0.1), the proxy was ready to run for
1.9 of the 2.0 s that it took to start, and used 0.13 s of CPU.

A child inherits the process type. `vp_spawn` therefore starts every program that
vphoned runs for a caller (`processes.spawn`, scripts, sessions, package tools)
as an `Interactive` daemon, which is what they were before. Without that the main
thread of a command would stay user-interactive for as long as it runs.
`vp_spawn_as` is for the worker alone.

The proxy moves itself to jetsam band 180 (`JETSAM_PRIORITY_DEFAULT`, the
worker's band) with `memorystatus_control(MEMORYSTATUS_CMD_SET_PRIORITY_PROPERTIES)`
as it starts; a failure is logged and the proxy carries on. launchd has no
jetsam entry for `com.vphone.vphoned` and starts it in band 40, while the
worker, which launchd does not manage, runs in 180. Jetsam empties band 40
before it reaches the foreground app (100), and the worker exits with the
proxy. On 2026-11-22 an iPad16,1 guest (iPadOS 27.0.1, 2 GiB, a
third-party app in the foreground) started a new worker 30 times, each after a
proxy that died without a log line or crash report, and after the last kill
none came back: the guest kernel kept running while every connection to 1339
was reset, until the VM was restarted about 11 hours later. Jetsam reports
were missing because `ReportSystemMemory` itself crashed writing them
(`BUG IN LIBDISPATCH: mach semaphore API failure`, the 27-on-26.4 libdispatch
failure). `memory.jetsam` shows both processes: before this change the proxy
read `priority 40, limit_mb 18` and the worker `priority 180, limit_mb -1`.

Right after that the proxy lifts its own memory limit with
`MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES`, active and inactive both `-1`,
which XNU turns into the default task limit (`memstat_set_memlimits_locked`),
the limit the worker already has. A failure is logged and the proxy carries
on. `vphoned.plist` has no `JetsamProperties`, so once a guest loads its
jetsam properties file (`devicetree-exp-syscfg_placeholders` gives
vphone600 guests D47's) launchd gives the proxy the generic daemon limit:
6 MB on a `minimal` iOS 26.5 guest, while the worker had 3376 MB. The proxy
runs near 1.5 MB, but a kill at that limit would take the guest's API with
it until launchd restarts it.

The proxy never initializes NIO, IcliKit, or the camera server, so it stays
small even where its limit could not be lifted (6 MB on the first guests
measured, 18 MB on that iPadOS 27.0.1 guest). A successful `agent.apply_update` worker exit
makes the proxy exit so launchd can restart the updated cached binary. If a
cached worker fails before binding, the bundled-binary fallback remains in
effect. Before it execs `/var/root/Library/Caches/vphoned`, the proxy
opens the binary and its `vphoned.api-v2` marker without following a link.
The two files and their directory must be root-owned and not writable by
group or other. The proxy hashes the descriptor it opened and execs the path
only while it still names the same device and inode. The guest has no
`fexecve`. Anything else leaves the bundled binary running. On a 26.6.2 VM, the proxy's physical footprint stayed near 1.4 MB
through 30 health requests and six app listings; the worker served those
requests without a PID change. Killing the proxy caused the worker to leave
and launchd to start one new proxy/worker pair. The worker's Jetsam snapshot
reported no per-process limit.

Host socket writes use `F_SETNOSIGPIPE`, so a guest disconnect becomes
an ordinary error instead of terminating `vphone-vm`. The host HTTP client
also times out stalled reads and writes. Camera frames use a duplicated
descriptor for each in-flight send; the original descriptor remains owned by
`VZVirtioSocketConnection` and is never manually closed. Camera sends and
local control socket operations have bounded timeouts. The optional TCP
proxy uses NIO channels and closes the paired channel when either side ends.

## Usage

```sh
vphone-cli vm launch <name> --api-listen 127.0.0.1:8765
# copy the value from the "[api] token:" line, or set VPHONE_API_TOKEN first
TOKEN=...
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8765/v1/health
curl -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
     -d '{"method":"device.snapshot","params":{}}' http://127.0.0.1:8765/v1/rpc
websocat "ws://127.0.0.1:8765/v1/events?token=$TOKEN"

# One script, with its value and whatever it printed.
curl -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
     -d '{"method":"script.eval","params":{"source":"api(\"device.snapshot\").name"}}' \
     http://127.0.0.1:8765/v1/rpc

# An interactive session. websocat sends what it reads as text frames, so pass
# --binary; it has no window size to report, so the terminal starts at 80x24.
websocat --binary "ws://127.0.0.1:8765/v1/shell?token=$TOKEN&cols=120&rows=40"
websocat --binary "ws://127.0.0.1:8765/v1/shell?program=bash&token=$TOKEN"
```

```swift
import Foundation
import VPhoneExternalAccessKit

let client = VPhoneAPIClient(
    baseURL: URL(string: "http://127.0.0.1:8765")!,
    token: token, // or nil to read VPHONE_API_TOKEN
)
let device = try await client.call("device.snapshot")
let apps = try await client.call("apps.refresh")
let socket = try client.openWebSocket()
try await socket.send("input.touch", params: [
    "phase": .string("down"), "x": .number(0.5), "y": .number(0.5),
])
let message = try await socket.next()
```

The listener accepts the address specified by the user. For local-only use,
pass `127.0.0.1` or `[::1]`. Any other address prints a warning: every machine
that can reach it needs only the token, which travels in clear text over
plain HTTP, so use it only on a trusted network.
