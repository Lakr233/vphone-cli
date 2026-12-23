`audio.volume {value?, category?}`, `audio.state`, `audio.host_latency {seconds?}` (`{seconds}`, plus `changed` after a set: the Mac output latency the sound plugin adds, see below; capability `audio_host_latency`) |# vphoned HTTP/WebSocket API

## Transport and ownership

`vphoned` listens on guest VSOCK port 1339 with SwiftNIO HTTP/1.1. A WebSocket
upgrade at `/v1/events` uses the same port. `vphone-vm` can expose that byte
stream on a host TCP address. After it admits a connection's first request
head with the API token (see [Access control](#access-control)), it opens one
VSOCK connection for that TCP connection and forwards bytes in both
directions; it does not translate HTTP or WebSocket messages. The one
exception is `GET /v1/host/screen`, which `vphone-vm` answers itself (see
[Host screen](#host-screen)). The host
listener is absent unless boot receives `--api-listen host:port`. Port `0`
asks the OS for an available host port and the actual address is printed
after the VM starts. The API is also usable from guest and host code that
connects to VSOCK 1339 directly.

## Access control

vphoned runs as root, and the API can read and write any guest file, list
the keychain and load launch daemons. It cannot tell a proxied connection
from the VM's own VSOCK client, so the host proxy and vphoned each apply a
check.

**Token (host proxy).** `vphone-vm` creates a token when the proxy starts: 32
bytes from `SecRandomCopyBytes`, in hex, new for each launch. It prints the
token after the API address:

```text
[api] HTTP/WebSocket API: http://127.0.0.1:8765
[api] token: 3f9c…
[api] send it as: Authorization: Bearer 3f9c…
```

To use a fixed token, set `VPHONE_API_TOKEN` before launching.
`vphone-cli vm launch` passes its environment through to `vphone-vm`. The
value must be 16 to 256 characters of `A-Z a-z 0-9 - . _ ~`; any other
non-empty value stops the launch. The proxy reads at most 16 KiB of the
first request head, waiting up to 10 seconds, and accepts the token in any
of these forms:

- `Authorization: Bearer <token>`, for HTTP and for WebSocket clients that
  can set headers
- a `token=<token>` query item, such as `ws://127.0.0.1:8765/v1/events?token=<token>`
- a `Sec-WebSocket-Protocol` value `vphone-token.<token>`; vphoned selects
  that protocol in its 101 reply

The comparison runs in constant time. A missing or wrong token, an oversized
head, or a malformed head gets `401 Unauthorized` and the connection closes
before any guest connection opens. A malformed head includes bare CR or LF,
control bytes, folded lines, or a space before a header colon. On success the
proxy removes the `Authorization` header and the `token` query item, so
`/v1/events?token=…` reaches vphoned as `/v1/events`. It forwards every other
byte unchanged. The token covers the whole TCP connection. vphoned closes
each HTTP connection after one reply, and a WebSocket stays on the connection
it was admitted on. If the guest closes the connection before sending any
reply byte, the proxy answers `502 Bad Gateway` with error code
`guest_closed` and closes; a reply already under way is never altered. A listen address other than loopback prints a warning.
The proxy then sends `Host: localhost` in place of the client's value, so
vphoned's Host check still passes. `VPhoneAPIClient` sends the token as a
bearer header on HTTP and as the `token` query item on WebSocket. It takes
the token from its `token:` argument or from `VPHONE_API_TOKEN`.

**Browser requests (vphoned).** Browsers apply no CORS to WebSockets, and a
page can send a form POST to any address. vphoned therefore refuses a request
that carries an `Origin` header, or a `Host` whose name is not `vphoned`,
`localhost`, `127.0.0.1` or `::1`. It ignores the port, and it allows a
request with no `Host`. The refusal is `403`, for WebSocket upgrades too. The
check runs before an upload to `PUT /v1/files/content` or
`/v1/clipboard/image` stages a file. Every `POST` must send `Content-Type:
application/json` or it gets `415`. That closes the no-preflight form and
`text/plain` routes. The VM's own client sends `Host: vphoned` and a JSON
content type, and `VPhoneAPIClient` sends the loopback address it connects
to. Neither sends `Origin`. GET routes only read. vphoned ignores a GET
request body, so `GET /v1/low-power-mode` cannot turn low power mode on or
off; use `PUT` with `{"enabled": true}`.

The `VPhoneExternalAccessKit` static library (`VPhoneKit/VPhoneKit.xcodeproj`) is an
unentitled HTTP/WebSocket client for `vphone-ui` and other macOS apps. The separate
`VPhoneVirtualMachineKit` static library exposes `VPhoneAPIProxy` to an app that owns
a `VZVirtioSocketDevice`. The
command-line executable remains unentitled and still launches `vphone-vm`.

The guest links IcliKit directly. App registration refresh is available through
`POST /v1/apps/refresh` or the WebSocket method `apps.refresh`. An optional
`directory` selects a bundle directory; omitted, it uses `/Applications` under
the bootstrap vphoned installed (vphoned runs from the system volume, and
knows which install it completed). `system.uicache` is the same call.
IcliKit verifies registrations by reading them back; a bundle it could not
register or verify is named in the error message. Since icli 0.7.17 a
registration builds the record uicache builds (entitlements, containerization,
data and group containers, plug-ins), a refresh registers again any app whose
record differs from it and leaves a matching one running, and Apple's apps and
other installers' apps are listed under `skipped`. `apps.register` refuses
those apps.
Since icli 0.8.0 a `PlugIns` entry that is not an app extension (a
`.bundle`, a `.framework`, or an `.appex` without `NSExtension`) no longer
stalls `apps.register` or `apps.refresh` and fails them with "did not record
the plug-ins"; a `refresh_incomplete` message names the app and the field.
Since icli 0.8.4 a refresh lists apps from LaunchServices' application
records and reads a registration only for the apps it plans to change: one
with nothing to do took 0.03 s on an iOS 26.6.2 guest, 0.53 s before.
`screen.screenshot` uses IcliKit's native screen capture and returns a base64
JPEG with `mime_type`, `width`, and `height`, at the panel's pixel size:
1179×2556 on a new iPhone17,3 machine, 1290×2796 on one created earlier.
The host's Save/Copy Screenshot menu decodes this guest image. It omits the
notch and cutout drawn by the host VM window.
Since icli 0.8.4 a native-resolution screenshot taken while SpringBoard is
not running (the boot logo, the respring spinner) is captured through the
render server at its real size; UIKit's capture came out magnified by the
screen scale.
Point input (`input.tap`, `input.double_tap`, `input.long_press`, `input.swipe`,
`input.drag`, and unnormalized `input.touch` or `input.touch_sequence`) uses one
validated, oriented default-main FrontBoard geometry snapshot when available.
For a unique available default-main monitor with numeric interface orientation
`0` and Boolean `geometry_available: false` at both levels, the whole operation
instead retains IcliKit's existing screen metrics and coordinate conversion.
`device.screen` and nested screen state use that same selection. This fallback
does not use FrontBoard dimensions, guess an orientation, or establish active
display accuracy beyond the existing IcliKit behavior. Malformed metadata,
contradictory flags, ambiguous display identity and an unknown orientation that
claims valid geometry remain refused. Active overrides also require bounds that
match the reported cardinal orientation. On refusal, nested screen state in
`device.info` and `device.state` reports `available: false` without geometry;
independent lock metadata remains available when it can be read.
Normalized touch, edge/multitouch and pointer input retain their existing spaces.
AX handlers are unchanged; this point-input adapter does not verify their
foreground-scene ownership or coordinate space.
tvOS retains its existing behavior and refuses point input.

Screenshot sizing: `screen.screenshot {max_dimension?, quality?, region?}` lets a
caller ask for a smaller image. `region` (`{x, y, width, height}`, points, the
capture's point space) crops first; `max_dimension` (integer, 1 or more) scales
the longer side down to it, never up; `quality` (0.1 to 1.0) is the JPEG quality,
0.8 when another param re-encodes. Any one of the three re-encodes in the
daemon, so only the final image crosses vsock; with none, the capture is sent
as it is. Every reply adds `point_width`, `point_height` (the screen in points)
and `region` (the region asked for, the full screen when none); `width`,
`height`, `bytes` and `coordinate_scale` describe the returned image, and
pixel `(px, py)` is the point `(region.x + px / coordinate_scale,
region.y + py / coordinate_scale)`, within one pixel. A bad region (missing or
non-numeric field, width or height of 0 or less, negative x or y, outside the
screen, under one pixel), `quality` or `max_dimension` fails with
`invalid_param` naming the param, the value and the valid range; nothing
is clamped.

`display.capture_active {}` returns a raw PNG in `base64`, with `source` and
`source_after` describing the active default-main display. Its binding normally
requires matching nonzero hardware UUIDs and a unique display ID and render name.
Some cover displays expose no UUID on either side. Both getters must have a
verified object ABI and return nil; unreadable or malformed UUIDs are reported
as null and refused. These UUID-less displays also require matching
FrontBoard and CoreAnimation render names, equal point scales, and native pixel
bounds equal to the FrontBoard reference bounds times that scale. A UUID present
on only one side, an invalid UUID, an ambiguous or capped inventory, or changed
metadata is refused. `identity_binding` identifies the evidence used; absent UUIDs
are omitted rather than synthesized. The PNG is neither rotated nor resized, and
orientation, color-profile and rendered-content verification remain false.

Capture, OCR and screen descriptions remain outside the point-input geometry
scope. Their coordinates are not implicitly interchangeable with active input
points, and this adapter does not select or verify a capture display.
`apps.install` accepts IPA and TIPA archives. IcliKit 0.6.8 validates and
extracts the archive, then calls vphone's signer on the temporary app bundle
before IcliKit copies it into a container, registers it, and owns rollback.
Since icli 0.7.18 an archive may expand to 8 GiB, in one entry or in all,
across up to 400,000 entries; a larger one is refused with the size it
expands to.
`apps.uninstall` delegates removal to IcliKit and requires `force=true`.
`POST /v1/bootstrap/install` (or RPC method `bootstrap.install`) accepts
`{"layout":"rootless"}` or `{"layout":"roothide"}` and installs the latest
published `Lakr233/Irisin` release as the selected bootstrap's initial app.
An optional `package_path` selects a guest-uploaded Irisin `.deb` instead.
The path must be `/var/root/Library/Caches/vphoned-irisin-<UUID>.deb`; vphoned
opens it without following symlinks, requires a regular file of at most 64 MiB,
and validates the Debian package name, architecture, app version, executables,
and launchd plist before installing. The Apps menu's Option alternate opens
a file picker, uploads the selected package, and chooses the layout. The default
menu item retains the verified latest-release download.
Rootless uses `/var/jb`. RootHide reuses the sole valid `.jbroot-<16 hex>` under
`/var/containers/Bundle/Application`, or creates
`.jbroot-000114514191980C` when none exists. The selected stem is zero padded
and its final byte carries RootHide's XOR checksum. Missing bootstrap directories are created,
an empty `Applications` among them, which the package watcher's app refresh reads.
A guest whose vphoned dyld runs as tvOS (`vphoned-tvos`: every Apple TV and
HomePod guest) has one layout, `roothide`, and one package, Irisin's
`appletvos-arm64e`; `rootless` is refused before anything is created
(`GuestBootstrapPlatform`). That package carries no app, so vphoned checks its
daemon, helper and plist, makes no data directory, registers nothing
(`registration` and `app_path` are null) and loads the daemon as on iOS. The
Apple TV HD's plain-arm64 userland takes the same package: Irisin's tvOS
binaries are arm64.
It selects the matching architecture, verifies the release
asset's GitHub SHA-256 digest and Debian control fields, then uses IcliKit to
extract the `.deb` into a temporary directory. It copies the full payload
into the bootstrap, creates Irisin's mobile-owned data directory, registers
the app with IcliKit, and loads the daemon through IcliKit. The data directory
is `Documents/wiki.qaq.irisin` in the app's home: the system's `/var/mobile`
on rootless, the jbroot's `var/mobile` on RootHide, where an uncontained
bootstrap app gets that as HOME (`CFFIXED_USER_HOME`) and dpkg puts package
data. mobile owns the home and `Documents`, so vphoned opens each level
relative to its parent without following a symlink, creates a missing level
owned by mobile (a missing jbroot `var` root-owned), refuses an entry that is
not a real directory, and sets the owner and mode through the directory
descriptor. It also attempts
to start the daemon; a launchd start error is returned as
`service_start_warning` while the installed bootstrap remains available.
On the iOS 26.6.2 RootHide test VM, launchd returned service-configure status
144 during installation, then started `irisind` on demand when Irisin opened
after a reboot.
RootHide's plist gets a physical daemon path and `__Patched`
marker before launchd reads it. This is a manual payload install: no maintainer
script runs. For this minimal vphone bootstrap, vphoned writes a real installed
`firmware` record with the guest iOS version to the selected root's
`Library/dpkg/status`; Irisin's installed list, resolver, and helper then read
the same record. If the status already contains firmware from another
bootstrap, vphoned preserves it. A vphoned-owned record is updated after an
iOS version change when vphoned starts. For RootHide, vphoned also creates
the `.jbroot` loader links in the bootstrap root and standard executable and
library directories. On startup it repairs missing links for an existing
completed installation without replacing links that point elsewhere. These
links let `@loader_path/.jbroot/usr/lib/...` dependencies resolve when a
package manager later installs tools such as `dash`. It then links every
bootstrap directory that holds a Mach-O file, and repeats that walk one
second after the root's `Library/dpkg` changes, so a package installed later
by Irisin, apt or dpkg is linked without a reboot.
The launchd and SystemHook spawn bridges also create a missing `.jbroot`
beside a bootstrap executable and its in-root dependencies just before it
starts, when the spawning process may write there. See
`Research/roothide_loader_links.md`.
In either layout, the same `Library/dpkg` change, and vphoned's start, also
refresh the bootstrap's `/Applications` as `apps.refresh` does. A package's
postinst and uikittools' trigger run `uicache`, which cannot register an app on
iOS 27, so an app installed by Irisin, apt or dpkg otherwise stays unregistered
until `apps.refresh` is called.
`POST /v1/bootstrap/firmware` (RPC `bootstrap.firmware`)
repairs the record for a bootstrap already identified by the completion marker
without running another install. The reply includes the tag,
bootstrap path, registration record, and launchd status. A successful bootstrap
writes `/private/var/db/vphoned/bootstrap.plist` on the writable data volume;
later requests refuse to bootstrap again while that record describes an installed
bootstrap. Without it, an earlier JSON record (`bootstrap.json` there, or
`.vphoned-boostrap-completed` beside the vphoned binary) is converted to the
property list and `bootstrap.json` is removed. Uninstall writes a tombstone so a
legacy record on a read-only system volume cannot reappear.
The VM window exposes the same operation at Guest > Install Bootstrap…;
choose Rootless or RootHide in the confirmation sheet. The item is enabled
when vphoned advertises `bootstrap_install`. Its sheet polls
`GET /v1/bootstrap/status` (RPC `bootstrap.status`) while installation runs.
The status reports `phase` and, during download, `downloaded_bytes` and
`total_bytes` when the server provides a length. A failed installation reports `phase: failed` and its failure text as `message`. The sheet shows the download
progress, then the installation result without closing.

`GET /v1/bootstrap/inspect` (RPC `bootstrap.inspect`) reports `roots`, the
rootless `/var/jb` and all valid RootHide `.jbroot-<16 hex>` environments found
on the guest, including the completed vphoned root if it is now missing.
`POST /v1/bootstrap/uninstall` (RPC `bootstrap.uninstall`) requires
`{"roots":["<paths from inspect>"],"force":true}` and removes all the listed
environments in one operation. The paths must still match the current
inspection result. A single `jbroot` is accepted for older clients only when
it is the only environment. A rootless `/var/jb` symlink is accepted only when its
target is a physical directory under `/private/preboot`; the target and link
are both removed. The daemon rejects a changed path and symlinked child
directories. It unloads each bootstrap's launch daemons, unregisters its apps,
deletes both rootless and RootHide roots, marks the completion record uninstalled,
then schedules a full guest reboot. `"reboot":false` skips the reboot; holding
Option on the Apps menu's uninstall item selects this mode. If cleanup fails, the
installed record remains so the operation can be retried. Irisin's mobile
Documents data outside the bootstrap is retained. Apps > Uninstall Bootstrap…
shows every path in a destructive confirmation alert before sending the request.

## Host screen

`GET /v1/host/screen` on the host proxy is a WebSocket that `vphone-vm`
serves itself; it never reaches vphoned. It is admitted with the same token
as every other request, and a `vphone-token.<token>` subprotocol is selected
in the 101 reply as vphoned does. A plain GET gets `426 Upgrade Required`.

Frames come from the VM display that Virtualization keeps for its window
(`_takeScreenshotWithCompletionHandler:`), with or without a window, so the
guest does no work for them: no screenshot, no JPEG, no base64. The guest is
asked only for `display.orientation`, at most once a second while a client is
connected; the first frame waits up to 0.5 s for that answer. `vphone-vm`
turns the frame upright, fits it into the requested box (the screen helper's
own rule: no enlarging, short side at least 240, even sides) and encodes it
with the hardware encoder in its own process: real time, low-latency rate
control, no frame reordering, key frames only on request, Display P3
primaries with the sRGB transfer and the BT.709 matrix in video range.

The client pulls one frame per text message:

```json
{"id":7,"codec":"hevc","box":[1280,1280],"fps":60,"bitrate":4000000,"key":false}
```

`codec` is `hevc` or `h264`; `box` is 1 to 8192 on each side, `fps` 1 to
240, `bitrate` 1 to 100 000 000. Each request gets one binary answer, in the
order the requests came: a 4-byte little-endian header length, the JSON
header, then the payload. The header always has `id` and then either
`error` (`{code, message}`, no payload) or `status`:

| `status` | Payload | Meaning |
| --- | --- | --- |
| `frame` | one access unit, 4-byte length-prefixed NAL units, no parameter sets | `key`, and on a key frame `record`: the `hvcC` / `avcC`, base64 |
| `unchanged` | none | every pixel is what the last frame encoded showed, and no key frame was asked for |
| `dropped` | none | the rate controller skipped the frame |

Every header with a `status` also has `session` (it changes with the codec,
the output size or the orientation, and the first frame of a session is a
key frame), `width` and `height` (the encoded size), `sourceWidth`,
`sourceHeight` and `scale` (the upright display in pixels and its pixels per
interface point, the VM's screen scale), and `captureUs` and `encodeUs`.
Each connection has its own encoder; a new connection starts at session 1.
Error codes: `bad_request`, `codec_unavailable` (no hardware encoder for that
codec or size), `display_unavailable`, `encoder_failed` (the next request
starts a new session) and `too_many_requests` (more than 16 waiting).

## HTTP and WebSocket contract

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

## Scripting sessions

A guest has no shell, and the `tvos` preset has neither debugserver nor any
Frida patch, so a script run with vphoned's own identity is the only way to
reach what the guest keeps to itself. The engine is IcliKit's probe (icli
0.10.0): its JavaScriptCore context, ObjC reflection bridge and REPL, run
inside the session process. vphoned adds only what icli leaves to the process
hosting the probe: `api()` answers with this catalog, and `proc.run` runs a
program. IcliKit opens JavaScriptCore at run time instead of linking it,
because iOS and tvOS ship it and watchOS does not, and vphoned reports
`script_js` in `capabilities` only where it can be loaded. `shell` is reported
everywhere, because the interactive route also runs a program from the
bootstrap.

Every session is a process of its own, spawned from vphoned's own executable
(`--session`), so it carries the same signature and entitlements as the
daemon and nothing else. A script that crashes, over-releases an object or
never returns ends its own session and no more: the worker keeps serving, and
`processes.list` shows nothing left behind. Each session leads its own
process group, so a program a script started dies with it rather than
outliving it as an orphan. None of the worker's startup has run in a session,
which is the one thing a script cannot work around: methods that depend on
state the worker set up at startup, such as the virtual camera or the
preloaded HID symbols, are not available through a session's `api()`.

`POST /v1/rpc` with `script.eval` takes `{source, timeout_ms?}` and answers
`{ok, result, output, crashed}`, or `{ok: false, message, output, crashed}`. A
script that throws is an answer rather than a failed request, so its output
comes back either way; `result` is the value described as text and `output`
is everything the script printed. `timeout_ms` defaults to 30000 and is
clamped to 1000 through 600000; a script that outruns it is killed with its group
and the request fails. `crashed` is true when the session died before it
could answer, and `message` then names the signal. `script.info` reports
`available`, `engine`, the globals below, and which of `bash`, `sh` and `zsh`
this guest's bootstrap actually has.

For an interactive session, upgrade `GET /v1/shell` to WebSocket. Admission
is the same as `/v1/events`: no `Origin`, a loopback `Host`, and the host
proxy's token in front of it. `program` selects what runs — unset or `repl`
for the probe's REPL (prompt `probe>`), a bare name resolved from the bootstrap's
`bin`, `usr/bin` and `usr/local/bin`, or an absolute path. `cols` and `rows`
set the initial terminal size. Each binary frame is a chunk of the terminal's
byte stream in either direction, so `^C` is simply byte 3 and the terminal
driver turns it into a signal. Text frames from the client are control
messages, `{"resize": [columns, rows]}` and `{"signal": "INT"}`; the server
sends one text frame last, `{"exit": status}` or `{"signal": number}`, and a
session that could not be opened at all sends `{"error": message}` and closes
with 1011. The session is a session leader with the terminal as its
controlling one, claimed by the child rather than by `posix_spawn`'s file
actions so the order never depends on the kernel's. Closing the WebSocket
hangs the terminal up, and a session still running three seconds later is
killed with its group. Output is written one frame at a time and the next
read waits for it, so a client that cannot keep up slows the session down
instead of filling the worker's memory.

Two things on the Mac open this route rather than asking a client to speak
WebSocket itself. The VM window has **Diagnostics ▸ Debug Session** (⌥⌘T), a
terminal view on a session of its own, closed with the window. And
`{"t":"shell"}` on the machine's `vphone.sock` hands that connection to the
terminal. The end of that client's input reaches the terminal as a `^D`
rather than hanging it up, because `nc` and pipes shut their sending half as
soon as their input runs out, so a pipe into `nc -U` runs as a script and
still gets the session's last output; only a client gone altogether hangs the
terminal up. See `Skills/vphone-guest-control/references/guest-socket.md`.
Both go through the
VM process's own VSOCK connection, so neither needs `--api-listen` or a token.

A guest runs at most 8 interactive sessions and 16 scripts at once. Each one
is a process, and a script holds its place in the concurrent queue the rest
of the API shares for as long as its timeout allows, so the request past
either limit is refused outright — `{"error": …}` and close 1011 for
`/v1/shell`, `operation_failed` for `script.eval` — rather than answered
slowly with everything else queued behind it.

The session's globals are `ObjC`, `api`, `fs`, `proc`, `console`, `print`
and `sleep`. `ObjC.use('NSProcessInfo')` and
`ObjC.classes.NSProcessInfo` both give a class, and methods are called by
name: an underscore stands for a colon (`setValue_forKey_(v, k)`), a bare
name takes one colon per argument, and a name written with colons is used as
it stands (`obj['setValue:forKey:'](v, k)`). Dispatch is `NSInvocation` over
the method signature the runtime reports, so every method it can describe can
be called and an `NSException` arrives as a JavaScript error rather than a
crash. A string, a number and a date come back as themselves; everything
else, collections included, stays an object, because converting an `NSArray`
would hand back a copy of something a script asked for in order to mutate.
`$value` converts one when that is what was wanted, `$class` names the class
and `$isClass` says whether it is one. A JavaScript array or object passed
where an object is expected is converted on the way in. Three things are
deliberately not supported: struct arguments and returns, which would need
the encoding's layout read out (`frame`, `bounds` and `operatingSystemVersion`
raise a refusal that names the type), pointer arguments other than null, and
variadic methods, which the runtime cannot describe. An `alloc` comes back as
an object and never as a value, because an allocated `NSString` is a
placeholder that raises on anything but an initializer.

`api(method, params)` runs any method in this catalog in the session's own
process and returns its result, raising `code: message` if it fails. `fs.ls`,
`fs.read`, `fs.write` and `fs.stat` are the root-privileged file operations,
`proc.run(path, args, input)` runs one program and collects
`{status, signal, stdout, stderr}`, and `console.log` and `print` write to
the terminal, or into `output` for `script.eval`. `proc.run` is vphoned's,
not icli's: the probe launches nothing itself, so the session defines `proc`
over `api('proc.run', {path, args, input})`, which only a session answers.
There is no `exit()`; `.exit` leaves the REPL. In the REPL, `^C` abandons a
half-finished statement while a line is being read; while a statement runs,
it ends the session, which the WebSocket reports as `{"signal": 2}`.

This opens no privilege the API did not already have: the same connection can
already write any file as root and load a launch daemon. What it does change
is how directly that privilege is reached, so the host proxy's token and the
loopback checks are the whole of the protection, exactly as for every other
method. Nothing in the daemon's entitlements is granted per session; a
session is vphoned. The daemon does carry `dynamic-codesigning` so that
JavaScriptCore can use its JIT, and JSC falls back to its interpreter by
itself where that is refused, so a guest whose AMFI declines it still runs
scripts, more slowly.

`display.metrics {}` reports configuration metrics from one owned default-main
FrontBoard layout. It returns `available`, `source: "frontboard_default_main"`
and `reason`; when available it also returns `display_id`, `bounds`,
`reference_bounds` and `point_scale`. Bounds are zero-origin rectangles in
FrontBoard points. The identity must be a positive 32-bit integer, dimensions
and scale must be finite and positive, and the monitor must be unique.
Missing or invalid configuration returns `available: false` with a reason.
An unknown interface orientation does not prevent this read. The report does
not select a panel from CADisplay inventory, infer orientation from dimensions,
verify a screenshot's pixels or establish an input coordinate transform.
The observation uses the same bounded monitor lifecycle as `display.layout`.

`apps.launch` returns a PID and `frontmost_verified`. IcliKit 0.6.8 checks
RunningBoard's live focal assertion and accepts it only when one real app owns
it. iOS 26.6.2 uses `SuspendableRole-UIFocal`; older systems may use
`Workspace-ForegroundFocal`. The Home screen's widget renderer can also hold
`UIFocal`, so the Kit excludes it. Since icli 0.8.5 it also leaves out every
app tagged hidden (`SBAppTags`), view services SpringBoard hosts in its own
interface such as the iPad Dock's folder stack, which made the Home screen
report `com.apple.DocumentManager.DockFolderViewService`; when several apps
hold the assertion, as with windows side by side in iOS 27, the one with the
`ForegroundFocal` jetsam priority wins. `apps.foreground` reports the Kit's
`verified` and `source` values. If no unique focal app can be confirmed,
a newly started process is reported with `frontmost_verified=false` and a
warning. A failed start or an already running app without foreground
confirmation remains an error.

Upload accepts an optional octal `mode` query parameter (default `644`) and
creates missing parent directories. Download follows file symlinks, matching
the previous file browser behavior. Uploads write to a temporary file and
replace the destination only after the complete request body is written. The
daemon pauses socket reads while disk writes are pending and removes an
unfinished temporary file after a disconnect.

`POST /v1/rpc` accepts `{ "id": "...", "method": "device.snapshot",
"params": {} }`. JSON operations return
`{ "type": "response", "id": "...", "result": { ... } }` or
`{ "type": "response", "id": "...", "error": { "code": "...",
"message": "..." } }`. The WebSocket accepts the same request JSON and sends
the same response shape; requests may complete out of order, so clients
correlate them by `id`. The socket also sends
`{ "type": "event", "event": "...", "data": { ... } }`. The initial event is
`connected`; changes to screen, frontmost app, or low power mode emit
`device.state` (vphoned checks them every three seconds while an event socket
is open, and not at all otherwise), and completed operations emit
`operation.completed`. Ping frames
receive pong frames. JSON WebSocket frames are limited to 1 MiB after
fragment reassembly.

A command that fails can add fields to the error object (`command_failed`
from `apps.remove_system` carries `results`; `apfs.snapshot.delete` carries
`reason`, `errno` and `retryable`). The machine's `vphone.sock` passes them on:
its `rpc` verb answers `{"ok":true,"result":{…}}`, or `{"ok":false,
"error":"<message>","guest_error":{…}}` with vphoned's error object
unchanged in `guest_error`; `error` stays the message string. `vphone-launchpad-cli
guest rpc` prints that object as JSON on the last stderr line.

SwiftNIO handles parsing, upgrade, masking, and backpressure. IcliKit 0.7.0
owns general device operations. Each HTTP or WebSocket request runs independently
on a concurrent worker queue, so a stalled system service does not block HID,
file browsing, or unrelated requests. The host serializes the input events it
sends so touch and key sequences retain their order. State polling uses its own
worker queue. `power.low_power_mode` uses IcliKit's completion-based powerd
setter and verifies the resulting state. The vphone-specific IPA signing remains
in native Objective-C.
Keychain listings combine IcliKit's accessible Security.framework attributes
with its protected database metadata. They return no value data, and possible
duplicates remain visible because the two sources have no stable join key.
The VM GUI uses HTTP over
VSOCK 1339 directly; host TCP forwarding is opt-in. The former length-prefixed
VSOCK 1337 protocol and duplicate ObjC command handlers have been removed.
The 1338 virtual camera stream remains. Each frame's JSON header carries
`"cams"`: `[0]` (Back), `[1]` (Front) or `[0,1]`; a header without it means
`[0,1]`, and an invalid value drops that frame but keeps the connection.
mobile owns `/var/mobile/Media/SimulatedCamera`. vphoned opens that
directory, its two frame files (`vphone-vcam-frame.shm` for camera 0 and
`vphone-vcam-frame-front.shm` for camera 1) and its `vphone-vcam.log` log
with `openat` and `O_NOFOLLOW`. It opens the log once at startup. An entry that
is not a root-owned regular file with one link is removed and created again
exclusively. Only after that does vphoned resize, chmod or map it.
At startup, the host compares the signed daemon hash from `/v1/health`; an update is uploaded through HTTP,
verified by SHA-256, made executable, and activated through launchd restart.
This intentionally breaks compatibility with guests that still have the old
daemon: install a guest image carrying this vphoned build before using the new
host control client.

## Method catalog

Every method is reachable through `POST /v1/rpc` and the WebSocket. The
original methods also have REST routes in `GuestHyperTextHandler.swift`; the
methods added with the host panels are RPC-only. Each area is one file,
`VPhoneDaemon/Daemon/GuestAPI+<Area>.swift`, and each method is a thin call
into the IcliKit function named in parentheses. `methods.list` is the authority
for result shapes: each method's `result` array lists its keys as `name`,
`type`, `required` and `open` (see "Method discovery"). This document does not
restate them; it keeps params and behaviour. Methods marked **force** refuse to run unless the
request carries `"force": true`.

| Area | Methods |
| --- | --- |
| Discovery | `methods.list` (capability `methods`, see "Method discovery") |
| Device | `device.snapshot`, `device.info` (snapshot plus network, screen, rotation, brightness, volume, low power, Developer Mode (the last answer amfid gave, refreshed in the background every 30 s; `{}` until it answers, and always on the tvOS 26.6 and HomePod 27.0 guests checked, whose amfid does not; `developer_mode.status` asks amfid directly and waits up to 10 s), agent, `device_name`, `ios_build`, `udid` — the `udid.set` override, else the guest's own UDID as usbmuxd lists it), `device.screen`, `device.network`, `device.displays` (a flat IOService probe of every display-ish object with its small properties — what the display stack bound; built for the foldable display work: `AppleParavirtGPU` `DisplayPortCount`, and each `AppleParavirtDisplay` width/height/`primary`), `device.ioreg {plane}`, `device.environment`, `device.basebin {archive?}` |
| Display, audio | `display.pose` (read-only SpringBoard pose snapshot: orientation, device_orientation, hinge, tabletop; reports unavailable for an unsupported ABI), `display.modes` (read-only CoreAnimation display bounds, native size, current/available modes, and virtual-mode selector availability; availability does not prove a mode change is supported), `display.brightness {value?}`, `display.rotation {orientation?}`, `display.posture {hinge, orientation?, tabletop?}` (a foldable guest's pose through SpringBoard's test-automation override, see below; capability `device_pose`), `display.orientation` (SpringBoard's interface orientation without a screen capture, for polling; `degrees` is null while SpringBoard has no answer; `device_degrees` is the way the device is held in the interface degrees that match it, which differs from `degrees` while the app in front or the rotation lock keeps the interface from following: the gravity provider's, present while it runs, and on a foldable that of SpringBoard's pose; on a foldable `fold_angle` is the virtual hinge's angle, or before the first fold that of the posture the guest started in, so a host can follow folds it did not ask for, and `screen_off` whether the panel is dark, so a host can keep the panel's frame from before off its window as it comes on (SpringBoard has the screen off and FoldDisplay saw the panel go off since it was last lit; the always-on Lock Screen keeps the panel on and is not dark); capability `display_orientation`), `display.rotation_lock {locked}`, `display.auto_lock`, `display.auto_lock.set {seconds}` (writes the mobile UserSettings input through cfprefsd and posts profiled's effective-settings notification, and returns an immediate readback; the caller must verify the effective value), `screen.unlock {passcode?, timeout_ms?}` (the display on and the Lock Screen passed, see below; capability `screen_unlock`), `audio.volume {value?, category?}`, `audio.state` |
| Input | `input.touch`, `input.hid {page, usage, down?, long_press?}`, `input.button {name}`, `input.key {name}`, `input.type {text, delay_ms?}`, `input.paste {text}`, `input.tap`, `input.double_tap`, `input.long_press`, `input.swipe {from: [x, y], to: [x, y], seconds?, steps?}`, `input.drag {points}` (answers `count`), `input.touch_sequence {events}` — gesture coordinates are screen points; `input.pointer {x, y, seq?, buttons?}`, `input.scroll {phase, dx?, dy?, x?, y?}` (capabilities `pointer_scroll` and `pointer_buttons`, see below) |
| UI | `ui.tree` (alias `accessibility.tree`), `ui.element_at`, `ui.tap_element`, `ui.element.activate {selector, action?}`, `ui.element.focus {selector}`, `ui.element.set_value {selector, value}`, `ui.element.attributes {selector}` (selector: `text`, `identifier`, `role`, `match?`, `index?` or `path`), `ui.wait`, `ui.wait_gone`, `ui.ocr {languages?, min_confidence?}`, `ui.describe`, `screen.screenshot {max_dimension?, quality?, region?}`; `accessibility.get {feature?}`, `accessibility.set {feature, value}` (see "Element actions and accessibility settings") |
| Processes | `processes.list {filter?, limit?, cursor?}`, `processes.kill {pid, signal?}` **force**, `processes.spawn {executable, arguments?, timeout_ms?, max_output_bytes?, max_capture_bytes?}`, `processes.output {output_id, stream, offset?, limit?, binary?}`, `processes.output_release {output_id}`, `memory.jetsam`, `memory.pressure` (only the three kernel memory sysctls, for polling) |
| launchd | `services.list {limit?, cursor?}`, `status`, `print`, `dump {limit?, cursor?}`, `disabled`, `start`, `enable`, `load`, `profile` (see below), `kickstart {label, kill?}` (`launchctl kickstart`, capability `service_kickstart`, see below); `services.stop`, `disable`, `remove`, `signal`, `unload`, `profile.apply {profile, groups?, allow?}` **force**, and `kickstart` with `kill` **force**; `launchd.getenv`, `setenv`, `unsetenv`. On tvOS, which never enables user sessions, they read the system domain alone; before icli 0.8.6 the foreground-user lookup trapped there and killed vphoned |
| Logs | `logs.syslog {seconds, process?, level?, max_lines?, subsystem?, category?, message_contains?}` (a bounded capture of at most 60 s; filters apply before the line cap), `logs.crashes {bundle_id?, limit?, cursor?}`, `logs.crash {path}` |
| HomeView distance | `homeview.distance.get`, `homeview.distance.set {mode, reset_environment?}` (capability `homeview_distance`; near/standard/far map to native detail2/1/0; automatic requires `reset_environment:true` and clears persona, display-style, detail and backlight overrides together). Unknown ownership is `mode:"unknown"`, `override_active:null`; readback does not prove a rendered UI change. |
| Darwin notifications | `notify.post {name, state?}` (`postDarwinNotification`; `state` is a UInt64, as a number or a decimal string, stored before the post), `notify.state {name}` (`darwinNotificationState`) |
| Network, security | `network.capture {seconds, interface?, filter?}` (writes a pcap in the guest scratch directory), `network.ipv4.get {interface?}`, `network.ipv4.set {interface?, method, address?, subnet_mask?, router?, dns?}`, `network.hostname.get`, `network.hostname.set {local_host_name?}`, `device.name.get`, `device.name.set {name}` (see below), `network.static_names.get`, `network.static_names.set {entries}`, `network.resolve {host, family?, port?, first_only?, timeout_ms?}` (see below), `security.ssl_killswitch` |
| Apps | `apps.list {filter?, limit?, cursor?}`, `search`, `refresh`, `launch`, `terminate`, `foreground`, `open_url`, `install`, `info`, `binary`, `data_dir`, `url_schemes`, `handlers`, `registration`, `register`, `network_policy {repair?}`; `apps.uninstall`, `unregister`, `unregister_dir` **force**; `apps.removed_system`, `apps.remove_system {bundle_ids, backup?, respring?}` **force**, `apps.restore_system {bundle_ids?, respring?}` **force** (removable system apps, see below) |
| OTA Apple app programs | `ota.apps.status`, `ota.apps.apply {force:true, removed_bundle_ids?:[]}` (capability `ota_system_apps`; reconciles removed Apple app registrations including placeholders against valid removal backups, then updates retained programs from the installed 24A446 payload; no caller-selected paths or third-party IDs; an omitted baseline infers only absent/placeholder apps, never installed apps; preserves user-data/group containers and original removal backups; see [the OTA runbook](Restore/data_preserving_full_ota.md#preserve-removed-system-apps-2026-10-25)) |
| System | `system.uicache`, `system.system_apps {visible?}`, `system.respring` **force**, `system.reboot {userspace?}` **force**, `system.shutdown` **force**, `developer_mode.status`, `developer_mode.enable`, `power.low_power_mode`, `time.timezone {identifier?, automatic?}`, `time.clock {time?, automatic?}` (see below), `diagnostics.self_test` |
| Cryptexes | `cryptex.list`, `cryptex.install {path, variant, persist?}`, `cryptex.uninstall {identifier}` (capability `cryptex`; only a guest restored as trusted darwinOS has `/usr/bin/cryptexctl`, see "Cryptexes" below) |
| Files | `files.list {limit?, cursor?}`, `mkdir`, `remove`, `rename`, `read {binary?, limit?, offset?}`, `write`, `find {limit?, cursor?}`, `copy`, `symlink`, `chmod`, `chown`, `plist`, `plist_set {value \| remove}` |
| APFS snapshots | `apfs.snapshots {mount?, limit?, cursor?}`, `apfs.snapshot.delete {mount?, name? \| prefix?}` **force** (only `orig-fs.disabled.rn-*`, see below) |
| Preferences, clipboard, location | `settings.get/set/delete`, `clipboard.get/set/clear`, `location.set/clear/current/services {enabled?}` |
| Motion | `motion.gyroscope.get`, `motion.gyroscope.set {x,y,z,enabled?}`, `motion.gyroscope.clear` (capability `motion_gyroscope`; finite JSON numbers in [-1000,1000] rad/s, all axes required; `enabled` defaults to true and must be a JSON Boolean; capability `motion_gyroscope_toggle` supports disabling while retaining configured axes; libvphoneattitude.dylib delivers raw Core Motion gyroscope updates at 0.002 rad/s resolution independently of HID) |
| Keychain | `keychain.list {class?}`, `add`, `delete`, `get`, `update`, `database` |
| Cellular services | With `cellular_services`, use `cellular.get` and `cellular.set`. Set `enabled`, `line1` and `line2` (off means absent, otherwise wcdma, lte, nrnsa or nr), and `data_line` (1 or 2, or 0 for data off). On iPhone and cellular iPad models, the default state is `enabled: true`, `line1: "nr"`, `data_line: 1`, `voice_line: 1` (Wi-Fi iPads default to `enabled: false`). Optional `line1_enabled` and `line2_enabled` default to true for installed SIMs. A disabled line retains its radio. `voice_line` defaults to the first enabled line or 0 if none. `carrier1` and `carrier2` are display names of up to 32 characters, defaulting to `Carrier` and `Carrier 2`. A set replaces the entire configuration. Pass the returned `state` as `expected_state` to reject conflicting line changes and merge independent voice and data selections. The token excludes carrier labels. Relaunch Settings on iOS/iPadOS 18+ after toggling simulation to refresh its Cellular / Cellular Data entry. Routing and calls are unchanged. |
| Barometer and altimeter | With `motion_altimeter`, use `motion.altimeter.get/set`. Set requires `pressure_hpa` (300–1100 hPa). Optional `enabled` defaults to true. Each relative altitude subscription starts at zero metres. |
| Motion vectors | With `motion_vectors`, use `motion.accelerometer.get/set` (device linear acceleration, ±16 g) and `motion.magnetometer.get/set` (reference field, ±1000 µT). Set requires finite x, y, z. Optional enabled defaults to true. False retains axes and removes the override. |
| Device attitude | `motion.attitude.get`, `motion.attitude.set {roll,pitch,yaw,enabled?}`, `motion.attitude.clear` (capability `motion_attitude`; degrees: roll/yaw [-180,180], pitch [-90,90], all finite JSON numbers required; `enabled` defaults to true, false retains angles; clear disables and zeros; stationary Core Motion pose in all four reference frames with independent raw sensor switches, `reference_frame` reports the default (`xArbitraryZVertical`), yaw from the frame's X axis (north in the north frames); library presence does not prove app delivery; see `Guest/virtual_attitude.md`) |
| Packages (read-only) | `packages.list`, `status`, `info {path}`, `compare`, `tweaks`, `repos` |
| Bootstrap | `bootstrap.install {layout}`, `bootstrap.status`, `bootstrap.inspect`, `bootstrap.uninstall {jbroot, force}`, `bootstrap.firmware` (see above) |
| Environment | `environment.status`, `environment.install {libraries: [{name, sha256}]}` (see below) |
| Profile UDID | `udid.get`, `udid.set {udid}`, `udid.clear` (see below) |
| Scripting | `script.eval {source, timeout_ms?}` (evaluated in a session process, capability `script_js`), `script.info` — the interactive form is the `/v1/shell` WebSocket, see "Scripting sessions" |
| Setup Assistant | `setup.status`, `setup.skip` **force** (sets `SetupDone`, `SetupFinishedAllSteps` and `SetupVersion` in `com.apple.purplebuddy`, restarts SpringBoard; while the first boot's data migration is still running it does not restart SpringBoard, which reads the keys when migration ends, and `respring` is `{restarted: false, reason: "data_migration_pending"}`; a restart FrontBoard ignored is refused with `reason: busy`, `retryable: true`, the keys already written); `setup.settle {timeout_ms?, poll_ms?, stable_polls?}` (read-only wait for first-boot work, see below); `/v1/health` carries `setup_pending` — see `Research/Guest/setup_assistant_skip.md` |

Every `input.*` method accepts optional `observe` (JSON boolean, default false)
and `observe_delay_ms` (JSON integer 0 to 5000, default 300; validated whenever
present). A value of another type fails with the invalid-request error (`invalid_param`) before
the action runs. With `observe: true`, after the action succeeds the daemon
waits `observe_delay_ms` and adds `observed` to the reply:
`{frontmost_bundle_id, frontmost_verified, ui_element_count}`. The foreground
state comes from the source `apps.launch` uses for `frontmost_verified`
(`frontmost_verified: false` when it is unconfirmed); `ui_element_count` is the
count of visible elements `ui.tree` reports, capped at 500 (500 means 500 or
more). An observe failure never fails the action: the reply carries
`observed: {observe_error}` instead. Without `observe`, replies are unchanged.

`input.hid` sends a keyboard/consumer usage with 16-bit `page` and `usage`.
Omitting `down` sends a 100 ms press; a Boolean `down` sends one transition.
Optional Boolean `long_press: true` requires an explicit Boolean `down` and
sets `KeyboardLongPress` on that transition. Send it on both the hold-down
and hold-up events; it does not wait for or detect a hold. The HomePod top cap
uses consumer page 12, usage 205 for Center, with ordinary down/up for taps
and long-press transitions for holds. Older vphoned builds lack this flag;
update the guest environment before testing center holds.

`display.rotation` also reads `accelerometer`: its persisted `degrees`,
`provider_running`, and the backboardd HID provider's status (enumeration,
service ID, pid, report interval, dispatch/failure counts and last error).
`orientation_sink` separately reports the native backboardd bridge's readiness,
last device orientation and delivery count. This is distinct from raw HID
dispatch, which by itself did not drive orientation on the research board.
When the provider is running, setting rotation first publishes a stationary
gravity pose matching the requested orientation. The existing SpringBoard
request and interface-orientation readback still decide success; a running HID
provider is not an acknowledgement that SpringBoard rotated. A refused request
(the app in front does not support the orientation, rotation is locked or the
screen is off) keeps the published pose, as a real device held that way stays
turned: SpringBoard turns the interface to it by itself once an app that
supports it comes to the front, the lock comes off or the screen comes on, and
`display.orientation` reports it as `device_degrees` meanwhile. With the
screen off the request publishes the pose alone and is refused at once: an
orientation request SpringBoard refuses with the screen off still turns
iPadOS's pointer (an upside-down one left the interface portrait and the
pointer upside down, so the mouse moved backwards). Asking again for the
interface's own orientation turns the pointer back but makes SpringBoard hold
that orientation until the device turns again, so it is done only on a guest
without the provider. SpringBoard's half of the provider hands the pipeline
the current device orientation each time the backlight comes on, so a turn
made with the screen off is applied on wake. The selected
`system-backboardd-cfw-accelerometer` patch installs this provider; older or
disabled guests retain their existing rotation path.

`display.auto_lock` reads Settings' Auto-Lock (`maxInactivity` in profiled's
`EffectiveUserSettings.plist`) and SpringBoard's `SBMinimumLockscreenIdleTime`.
SpringBoard honors Auto-Lock only while unlocked; on the Lock Screen it turns
the screen off after six seconds unless that key says otherwise. vphoned keeps
the key at "never" while Auto-Lock is Never and removes it when Auto-Lock is
anything else (`VPhoneDaemon/Daemon/GuestLockScreenIdle.swift`), at startup
and whenever the settings change. SpringBoard reads the key when it starts, so
a newly written one holds from the next boot or respring. Measurements:
`Research/Guest/lock_screen_idle_timer.md`.

Since icli 0.8.4 `device.environment` and the package methods see a
bootstrap vphoned installed. vphoned runs from the system volume, outside
the bootstrap, and icli found no RootHide root from there: the report said
no bootstrap, and `packages.list` and `packages.status` looked for
`/var/lib/dpkg/status`. icli now finds the one `.jbroot-<16 hex digits>`
directory in `/var/containers/Bundle/Application` (`jbroot_source` is
`filesystem .jbroot`), and reads dpkg's database from the root's
`Library/dpkg` when `var/lib/dpkg`, a link the dpkg package ships, is not
there yet. Both methods answer in either layout as soon as
`bootstrap.install` has written the `firmware` record. A RootHide root
directory left by an install that did not finish is found the same way;
`bootstrap.inspect` tells a completed install (`jbroot`) from a root that
is only there (`roots`).

`/v1/health` also carries `mobilegestalt_restart_pending`. At startup vphoned
removes libMobileGestalt's cache,
`/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist`,
when it is older than the Preboot `devicetree.img4` the guest booted: its
answers were worked out from an older tree
(`VPhoneDaemon/Daemon/GuestMobileGestaltCache.swift`). Running processes keep
the answers they read, so the field is true from that removal until the guest
restarts, also across a vphoned restart in the same boot; vphoned does not
restart the guest itself. See `Research/Guest/virtio_sound.md` §7.

On an iPhone whose board has an Always On display, vphoned then answers
DeviceSupportsAlwaysOnDisplay and DeviceSupportsAlwaysOnTime yes in that
cache's `CacheExtra`. `cfw install` and `cfw update-environment` mark such a
board with `/product/vphone-always-on-display` (the iPhone product repair);
vphoned waits for libMobileGestalt to write the cache, adds the two answers
once, and sets `mobilegestalt_restart_pending` as for a removal. The tree cannot
carry the answers itself: the board's `/arm-io/disp0` `always-on-time` also
answers the display flipbook yes, which the paravirtual panel cannot do (see
`Research/0_binary_patch_comparison.md`, "Always On display").

At startup vphoned also stores `ProductIDOverride` 8010 in
`com.apple.audio.virtualaudio` for user mobile, on an iPad or iPhone guest
that has the sound plugin (`VPhoneDaemon/Daemon/GuestVirtualAudioProduct.swift`).
VirtualAudio reads the key before it derives a ProductID, and the one it
derives on a VM never initializes. A value already stored is replaced;
`VPhoneVirtIOSoundProductID` in `com.apple.coreaudio` names another ID, and 0
there leaves the key alone. See `Research/Guest/virtio_sound.md` §6.

`screen.unlock` reads the lock state, then turns the display on with
`SBSUndimScreen` (no toggle, unlike a power press) and presses Home to dismiss
the Lock Screen: a passcode-free guest goes to the Home Screen, a guest with a
passcode gets the passcode pad, into which `passcode` is typed
(`VPhoneDaemon/Daemon/GuestScreenUnlock.swift`). A lit, unlocked guest returns
at once; a dark but unlocked one is only woken. A guest with a passcode needs
`passcode`, entered once and never retried; without it the call fails before
any key is sent. It needs no private entitlement. `timeout_ms` is 1000–60000,
10000 by default. Measurements: `Research/Guest/screen_unlock.md`.

A machine with `unlocksAtStartup` in its `config.plist` (`vphone-cli vm config
<name> --unlock-at-startup on`, Device > Unlock at Startup in the VM window, or
the Startup section of a machine's Settings in Launchpad) has `vphone-vm` call
`screen.unlock` with a 60 s timeout when a vphoned that has just started
connects. `/v1/health` carries `instance`, a UUID vphoned makes when it starts,
so the host tells a start (guest boot, userspace reboot, a vphoned update) from
a probe it lost and found again; only a new instance is unlocked. A guest still
in Setup Assistant is left alone.

A machine with `syncsHostLocation` in its `config.plist` (`vphone-cli vm config
<name> --sync-host-location on`, Features > Location > Sync with Host in the VM window,
or the Location section of a machine's Settings in Launchpad) has `vphone-vm`
send each fix of the Mac's location as `location.set` while vphoned is
connected. Absent means off, in a window and headless alike. When the guest
answers `location_services_off`, the window says so once, and `vphone-vm`
offers the last fix again every 10 s until the guest takes it, since the Mac
sends a new one only when it moves. A preset or a replay pauses sync for that
run without changing the setting.

`input.pointer` and `input.scroll` (capabilities `pointer_scroll` and
`pointer_buttons`, advertised by iPads and opted-in iPhones; REST
`POST /v1/input/pointer`, `POST /v1/input/scroll`) point, click and scroll the
way an iPad with a trackpad does, instead of with a finger. iOS acts on them on
an iPad, and on an iPhone only with AssistiveTouch on, whether or not the
iPhone advertises them. Both methods answer `unavailable`, sending nothing,
when AssistiveTouch is off or cannot be read on an iPhone, and on every other
guest. They drive IcliKit's virtual
pointing device (`pointerMove`, `pointerScroll`; a HID user device with an
absolute position, `Sources/IcliPrivate/Pointer.m` in icli), which vphoned
creates on first use and keeps while it runs; iPadOS then shows a pointer,
which hides itself after a few seconds without movement.

- `input.pointer {x, y, seq?, buttons?}` puts the pointer at x, y: 0...1 from
  the top-left corner of the interface as it is shown, in any orientation.
  `buttons` are the buttons held from that move on, a whole number 0...7: bit
  0 primary, bit 1 secondary, bit 2 middle; without it none are held. Holding
  one is a pointer click, which iPadOS answers as a trackpad's, not as a
  touch. Requests run concurrently, so a client that sends moves without
  waiting for each answer numbers them with an increasing `seq` (a whole
  number up to 2^53); a move that lands after a higher one is dropped,
  buttons and all, and still answers. Without `seq` every move is applied. A
  client therefore sends button changes in order, and no move numbered past
  one until it has been answered.
- `input.scroll {phase, dx?, dy?, x?, y?}` sends one scroll event to the view
  under the pointer, after moving the pointer to x, y when they are given; the
  buttons held stay as they are.
  `phase` is `began`, `changed`, `ended` or `cancelled`: `began` first, a
  `changed` per delta, then `ended`. `dx` and `dy` are interface points with a
  browser wheel event's signs, positive `dy` toward the end of the content,
  under the guest's natural scrolling setting (on by default); each is at most
  10000.

A click under a visible pointer has to be the pointer's. iPadOS ignores a
touch on an alert's button while the pointer hovers it, until the pointer has
hidden itself: on an iPadOS 26.6.2 guest a touch within 0.3 s of the pointer
moving onto SpringBoard's Remove App Cancel button failed 6 times out of 6;
with a Mac click sent as `buttons` the VM window closed it on the first
click every time, after resting on the button. The window therefore sends a
Mac click as `buttons` on a `pointer_buttons` guest, and keeps touches for
`vphone.sock`'s `tap` and `swipe` and the back gesture. IcliKit sends a
button change as a button event rather than a report bit: backboardd never
releases a button that a report pressed, and a stuck button loses every
later click of every pointing device.

The view moves by the deltas and by nothing else: iPadOS does not run on
after `ended`, so a client that wants a trackpad's momentum sends it as more
`changed` deltas first. The first few points of a scroll start the gesture
and do not move the view (about 15 points on iPadOS 26). Both answer with
IcliKit's error, `unavailable` or `failed`, when the device cannot be made or
is not ready yet.

`cryptex.install` (capability `cryptex`) takes a `.cxbd` directory the host
has uploaded under `/var/mobile/Documents/vphone-cryptexes` and the variant it
was created with. It runs cloudOS's `cryptexctl personalize --host-identity`,
which asks Apple's signing server for this guest's ticket (the guest needs
network), into `<name>.personalized/` beside it, then `cryptexctl install
--print-info` on the result; `output` is what install printed and
`personalized` the path it installed. With `persist: true` vphoned keeps the
cryptex under `/var/db/vphoned/cryptexes/<identifier>` and installs it again
when it starts after a reboot, with the kept ticket or, if cryptexd refuses
that, personalized again. It never passes cryptexctl's `--persist`: cryptexd's
own reinstalls at boot run in parallel and can panic TXM. All cryptexctl runs
take turns. `cryptex.list` is `cryptexctl list`, with `persisted` the
identifiers vphoned keeps; `cryptex.uninstall {identifier}` is `cryptexctl
uninstall` and forgets a kept cryptex.
Each refuses with `unavailable` on a guest without `/usr/bin/cryptexctl`,
which only `filesystem-exp-trusted_darwinos` adds; when cryptexctl fails the
error is `invalid_operation` with cryptexctl's own output in the message. The VM window's Apps › Install Cryptex… builds
the cryptex from a folder, uploads and installs it; see
[the trusted darwinOS note](Firmware/trusted_darwinos_cryptexes.md).

`time.timezone` (capability `timezone`; REST `GET/PUT /v1/timezone`) returns
`{identifier, automatic, seconds_from_gmt}`: the Olson name
`/var/db/timezone/localtime` points to under `/var/db/timezone/zoneinfo`, and
whether timed sets the zone automatically; IcliKit does the work. `{identifier}`
pins the zone: it turns the automatic time zone off through CoreTime (`TMSetAutomaticTimeZoneEnabled`,
which timed accepts only with the `com.apple.timed` entitlement) and asks
tzlinkd to re-point the link through libutil's `tzlink` (`com.apple.tzlink.allow`);
tzlinkd then posts `SignificantTimeChangeNotification`, and notifyd's
`monitor` on the link (`/etc/notify.conf`) posts `com.apple.system.timezone`,
so SpringBoard's clock changes at once. `{automatic: true}` hands the zone
back to timed. Both add `changed`. `vphone-vm` sends the Mac's zone after
every connect and whenever the Mac's zone changes (`VPhoneTimeZoneSync`), so
the guest's clock reads the same local time as the host.

`time.clock` (capability `clock`; REST `GET/PUT /v1/clock`) reads and sets the
guest's clock (seconds since 1970) and whether timed sets it (CoreTime's
`TMIsAutomaticTimeEnabled`). `{time}` is the Mac's time. A
guest within a second of it is left alone, and so is one with automatic time
off, whose clock was set by hand in Settings. Otherwise vphoned offers the
time to timed as an NTP result (`TMSetSourceTime`, which timed takes only with
`com.apple.timed` and `NTP` in `com.apple.timed.sources`), up to six times,
and timed sets the clock and posts the time change itself. The answer adds
`offset`, the Mac's time less the guest's before the offer, and `changed`. A
clock that has not moved after six offers fails the request: timed holds a
time it trusts more. `{automatic}` turns automatic time on or off
(`TMSetAutomaticTimeEnabled`) and adds `changed`; with `time` it is applied
first. `vphone-vm` sends the Mac's time after every connect, every minute,
when the Mac wakes and when the Mac's clock is set (`VPhoneClockSync`). The
analysis is in `Research/Guest/host_clock_sync.md`.

`audio.host_latency` (capability `audio_host_latency`) reads or sets what the
Mac's output device adds after its mixer, in seconds, which the guest's
sound plugin adds to its speaker's output latency so a player in the guest
holds its picture back by as much (`VPhoneDaemon/Daemon/GuestAPI+AudioLatency.swift`).
Without `seconds` it returns the stored value or 0. `seconds`
(0 to 1) stores it as `VPhoneVirtIOSoundHostLatency` in `com.apple.coreaudio`
for user mobile, posts the Darwin notification
`com.vphone.audio.host-latency` so a running audiomxd reads it again, and
reports whether it changed; a value within 10 µs of the stored one is
neither written nor posted (`changed: false`). `vphone-vm` sends the default
output device's device latency + output stream latency after every connect and whenever the default output device or one of
those changes (`VPhoneHostAudioLatencySync`). See
`Research/Guest/virtio_sound.md` §6, "Picture against sound".

`network.ipv4.get` and `network.ipv4.set` read and write the IPv4 settings of
one interface (default `en0`) in configd's network preferences,
`/var/preferences/SystemConfiguration/preferences.plist`, through SCPreferences
resolved with `dlsym` (`VPhoneDaemon/Native/vphoned_network.m`). Both return
`{interface, service, method, managed, address?, subnet_mask?, router?, dns}`;
`set` adds `changed`. `set` with `method: "manual"` needs `address`,
`subnet_mask` and `router`, and takes `dns` as an array; it commits and applies
the preferences, so the address changes at once and survives a reboot. A
manual configuration vphoned writes is marked `VPhoneManaged` in the service's
`IPv4` and `DNS` dictionaries. `method: "dhcp"` undoes only a marked one; an
address the user set in the guest's own Settings is left alone and reported
with `changed: false`. `vphone-vm` calls `set` after every connect with the
setting its network plan derived from the VM's `config.plist`
(`VPhoneNetworking.plan`), so the guest is held to that address.

`network.hostname.get` and `network.hostname.set` read and write the guest's
mDNS name, `System/Network/HostNames/LocalHostName` in the same preferences;
both return `{local_host_name, managed}`, and `set` adds `changed`. `set` with a
`local_host_name` (one DNS label) replaces the name and records the one it
replaced; `set` with none or null puts that one back. A name vphoned did not set
is never changed by a null. `vphone-vm` calls `set` after every connect with the
VM's `localHostName`, or null when it has none.

`device.name.get` and `device.name.set` read and write the device name the
guest is pinned to, the one Xcode, `devicectl` and Finder show
(`VPhoneDaemon/Daemon/GuestAPI+Device.swift`). Both return `{name}`, null when
the guest shows its own; `set` adds `changed`. `set` with a `name` (not blank,
at most 255 UTF-8 bytes, no control character) stores it as `DeviceName` in
`/var/db/vphone/devicename.plist`; with none or null it removes the file. On a
change vphoned applies configd's preferences unchanged, so configd publishes
again and `libdevicename.dylib` pins the new name at once, and posts
`com.apple.mobile.lockdown.device_name_changed`. The file outlives a reboot.
`vphone-vm` calls `set` after every connect with the VM's name. See
`Research/Guest/device_name_pinning.md`. `set` also returns `reboot_required`,
true after a change: lockdown readers (Finder, `ideviceinfo`, `idevicename`) follow
at once, but CoreDevice (Xcode, `devicectl`) reads the name once per handshake
and the DHCP lease keeps the host name it was requested with, so both show the
new name after the guest restarts. A clone of a template boots with the
template's pin until `vphone-vm` connects. `device.info` carries
`device_name: {name, own_name}`: the pinned name (null when none) and the
guest's own `System/System/ComputerName` in configd's preferences, which a
clone inherits.

`services.kickstart {label, kill?}` (capability `service_kickstart`, icli
0.9.2) is `launchctl kickstart`: launchd spawns the job now, whether or not
its launch conditions hold, and answers the new `pid`. A running instance is
left alone and the answer says `unchanged`. With `"kill": true` (**force**)
launchd kills the running instance, waits for it to exit and spawns a new
one, which runs the program as it is on disk now. This is how a re-deployed
daemon takes over: `services.load` of a label launchd already holds is a
no-op, so a new binary would otherwise wait for the next reboot. Kickstarting
vphoned's own label with `kill` ends the process answering the call; the
caller sees the connection drop and reconnects to the new instance.
On iOS 27 launchd allows kickstart only to a caller holding
`com.apple.private.xpc.service-configure` and `service-attach`, which
vphoned's entitlements carry; it answers success with the running pid
rather than EALREADY when nothing changed, and icli reports that as
`unchanged` too.

`services.profile` (capability `service_profile`) reports the service profile
and `services.profile.apply` **force** applies one
(`VPhoneDaemon/Daemon/GuestAPI+ServiceProfile.swift`, lists in
`GuestServiceProfile.swift`). A profile is a set of launchd jobs turned off
with the same override as `services.disable`; launchd honors it from the next
boot, so the guest has to restart. `apply {profile, groups?, allow?, disable?}`:

- `profile: "trimmed"` disables the default groups of the list for the
  guest's iOS major version (`base` has 133 labels on iOS 27 and 127 on iOS 26,
  including `modelmanagerd`; `app_store`, appstored and itunesstored;
  `signin_followup`, followupd and appleidsetupd), plus the optional groups
  named in `groups` (`accounts`: akd, amsaccountsd, appleaccountd, after which
  the guest cannot sign in to an Apple Account), plus the launchd labels in
  `disable`, minus the labels in `allow`. `allow` keeps a selected label,
  such as `com.apple.modelmanagerd` for Photos Spatial Scene. `disable` trims
  a label the groups do not name; an invalid label is refused, and a label
  in both lists stays. Only iOS 26 and 27 have a list; on another version it
  fails with "No trimmed service list for iOS N".
- `profile: "none"` turns back on only the labels the profile disabled, on any
  version. `allow` and `disable` are ignored.
- A label already disabled by somebody else (the OTA block, a user in the
  Services panel) is skipped and never recorded, so `none` leaves it disabled.
  A recorded label the profile no longer selects is turned back on. The jobs
  in `GuestServiceProfile.neverDisable` (sleepd, generativeexperiencesd,
  CommCenter and its helpers,
  cloudd, NanoRegistry, mobileassetd, storekitd, vphoned, and what vphone's
  features use) are refused whatever names them, including `disable`.
- The labels the profile owns go to `/var/db/vphoned/service-profile.plist`
  (`Profile`, `ListVersion`, `iOSMajor`, `Groups`, `Allow`, `Extra`, `Labels`,
  `Updated`). `Allow` is the catalog labels `allow` kept. `Extra` is the
  `disable` labels that were not already in the chosen groups. The result's
  `allowed` and `extra` are those lists. A second apply with the same
  arguments changes nothing.
- In the result `disabled` and `enabled` are what this call changed, `kept` what was already the profile's, `owned` how many labels the
  record holds. `reboot_required` is true when this call changed something or
  a label the profile owns is still running. A failure on one label is listed
  in `failed` and the others still apply.

`services.profile` reports the recorded profile: `disabled` are
the recorded labels still disabled, `enabled_since` recorded labels somebody
turned back on, `running` recorded labels still running until the next boot.
See `Research/Guest/service_trimming.md`.

`setup.settle` (capability `setup_settle`) waits until the guest's first-boot
work has settled and returns, without changing anything
(`VPhoneDaemon/Daemon/GuestAPI+FirstBoot.swift`, conditions in
`GuestFirstBootSettle.swift`). It polls every `poll_ms` milliseconds (default 5000,
1000–30000, fractions of a second kept) and is settled when, over the last `stable_polls` polls (default 3,
2–20), `/private/var/staged_system_apps` is empty or absent (installd expands
the removable system apps from it on the first boot), the number of
registered apps did not change, installd used less than 0.2 s of CPU
between polls or was not running, and in the latest poll data migration is
not running: `com.apple.migration` for user mobile records
`kern.osversion` as `LastSystemVersion` or as `DMLastMigrationResults`'s
`buildVersion`, or, with neither recorded, DataMigrator's XPC service
(`com.apple.datamigrator`) is not running. The domain is empty until a fresh
restore's first migration ends. `timeout_ms` defaults to 90000 and is capped at
110000 (the reply echoes the effective `timeout_ms`, `poll_ms` and `stable_polls`, with `polls` and `elapsed_ms`), because the host waits at most 120 s for one answer; a caller that needs
longer calls again. A timeout is not an error: it returns with `settled:
false` and `reasons` naming the conditions still unmet; `signals` holds
`staged_system_apps` (entries, null when unreadable), `app_count`,
`app_counts` (the window), `installd_pid`, `installd_cpu_seconds`,
`installd_cpu_delta`, `setup_pending` and `data_migration_done` (`false`
while the record is missing and DataMigrator runs; null when the build is
unknown, or nothing is recorded and DataMigrator is not running, which does
not hold the verdict back).

`VPhoneDaemon/Tests/run-logic-tests.sh` builds the guest-independent parts of
these three (the lists and their bookkeeping, the settle verdict, the device
name rule) for the Mac and checks them; it needs no guest.

`network.static_names.set` replaces the names the guest resolves locally, given
as `entries: [{address, names}]` (IPv4 only; an empty list withdraws them).
vphoned registers each name as a LocalOnly, known-unique A record with the
guest's own mDNSResponder (`VPhoneDaemon/Daemon/GuestStaticNames.swift`), the
kind of record an `/etc/hosts` line becomes: an IPv4 lookup of the name returns
that address alone, at once, without a query on the wire or cached answers. It
saves them and registers them again when it starts; `get` lists them.
`vphone-vm` sets this Mac's `<LocalHostName>.local` after every connect.

`network.resolve` runs `getaddrinfo` in the guest (`family` `ipv4`, `ipv6` or
any) and returns the addresses in the
resolver's order; a failed lookup is `status: error` with the resolver text as `message`. With `port`, each address is also connected to for up to two
seconds and reports `connect`, `connect_ms` and the `local` address used, which
names the interface the connection left from; `first_only` connects to the
first address only, as a client that does not fall back would.

`processes.spawn` (route `POST /v1/processes/spawn`) is a bounded diagnostic escape hatch for guest-internal
investigation. `executable` is `ps` (`/bin/ps`) or `launchctl`, found in the
guest's bootstrap under `jailbreak.jbroot` at `bin`, `usr/bin` or
`usr/local/bin`, first executable wins. A guest without a
bootstrap, or a bootstrap without launchctl, returns `unavailable`. On roothide
launchctl reads path arguments inside the jbroot view:
`/Library/LaunchDaemons/x.plist` means `<jbroot>/Library/LaunchDaemons/x.plist`.
The reply's `executable` is the path that ran. For logs use `logs.syslog`.
Arguments are passed directly without a shell and are
limited to 16 items, 256 bytes per item, and 2048 bytes total. `timeout_ms` is
between 100 and 10000 (default 3000). The reply includes the child PID, timeout
flag, exit code or signal, and UTF-8 stdout/stderr. It is intentionally insufficient for
arbitrary code execution; future poster-extension tracing must stay within this
allowlist or use a separately reviewed diagnostic binary.

**Spooled spawn output.** vphoned writes each of stdout and stderr to a file
under `/var/root/Library/Caches/vphoned-spool/<output_id>/` while the child runs,
so memory stays bounded and the child never blocks on a full pipe. The reply
carries an inline first page per stream of at most `max_output_bytes` raw bytes
(integer 1 to 65536, default 65536), cut at a UTF-8 character boundary; invalid
bytes decode to U+FFFD, so the text is at most 3 times that. `stdout_total` /
`stderr_total` are the bytes captured, `stdout_truncated` / `stderr_truncated`
(always present) say the inline page is shorter than the capture, and
`capture_truncated` (always present) is true when a stream hit
`max_capture_bytes` (integer 1 to 16777216 per stream, default 2097152): past it
the rest is read and discarded, and the child still runs to exit. When either
stream is truncated the reply also has `output_id` and `output_dir`
(`/var/root/Library/Caches/vphoned-spool/<output_id>`, files `stdout` and
`stderr`); a timed-out spawn drops its spool and has neither. Read the rest with
`processes.output {output_id, stream: "stdout"|"stderr", offset?, limit?, binary?}`
(`offset` raw bytes 0 to 1099511627776, `limit` 1 to 65536 default 65536): the
reply is `data` (the slice as UTF-8 with the end cut on a character boundary, or
the base64 of exactly the raw bytes with `binary: true`), `total` (raw bytes
captured) and `next_offset` (offset plus raw bytes returned) only when more
remains; an offset past the end returns empty `data`. `files.read` on
`<output_dir>/stdout` with `offset` (raw bytes, 0 to 1099511627776, default 0)
reads the same bytes and keeps its text/`binary` and `limit` behavior (default
cap 512 KiB, `size` is the whole file). Whenever `files.read` gets `offset` or
`limit`, its reply also has `total` (the file's raw bytes) and, only while
`truncated`, `next_offset` (offset plus raw bytes returned), so it pages like
`processes.output`. `processes.output_release {output_id}`
removes the spool and returns `{released: true}`. A spool lives 10 minutes, the
spool dir is capped at 64 MiB and the oldest spools are evicted first; a spawn
that cannot fit fails with code `unavailable` ("spool full"). A released,
expired or evicted `output_id` fails with code `not_found`; repeat
`processes.spawn`. A malformed `output_id`, `stream`, `offset`, `limit`,
`max_output_bytes` or `max_capture_bytes` fails with code `invalid_param`. The spool dir
is private (daemon-owned 0700) and vphoned removes every spool when it starts.

**Bounded list replies.** `apps.list`, `processes.list`, `services.list`,
`services.dump`, `files.list`, `files.find`, `apfs.snapshots` and `logs.crashes`
take `limit` (integer 1 to 1000, default 200) and `cursor` (string) and return
at most `limit` entries from the cursor in their existing array key, plus
`total` (entries before paging) and `truncated`. When `truncated` is true the
reply also has `next_cursor`; pass it as `cursor` for the next page. The last
page has `truncated: false` and no `next_cursor`. An existing `count` is the
number of entries returned. A bad `limit` or `cursor` fails with code
`invalid_param`. A cursor is an offset into a fresh listing, so guest
changes between calls can shift entries. `processes.list` is sorted by `pid`,
`apps.list` by `bundle_id` then `path` and `files.find` by path before paging.
The paging runs in vphoned after the listing is built, so `services.dump` still
does its full dump; `files.find` pages over icli's 500-match ceiling.

`processes.list` joins icli's kernel process list with `proc_pid_rusage`
footprint, resident size and CPU time (`VPhoneDaemon/Native/vphoned_process.m`),
the jetsam priority band and limit, and the RunningBoard bundle identifier.
Account passwords, boot logo rendering and package installation, removal and
repository changes are deliberately not exposed. `/v1/health`
lists the new areas in `capabilities` (`device_info`, `display`, `audio`, `input_gestures`,
`ui_inspection`, `processes`, `services`, `logs`, `network_capture`,
`app_details`, `system_control`, `system_shutdown`, `file_tools`, `packages`, `environment_update`, `udid_override`, `setup_skip`, `setup_settle`, `service_profile`, `service_kickstart`, `network_ipv4`, `network_hostname`, `device_name`, `network_static_names`, `network_resolve`, `display_auto_lock`, `screen_unlock`, `methods`) so a host can hide
panels an older agent cannot serve. icli failures reach the caller with
icli's own error `code` (`failed`, `unavailable`, `device_locked`, …) and
message.

## Names from before the renames

Methods and params follow one set of rules: failure text is `message`, every
timeout is `timeout_ms` in milliseconds, `input.swipe` takes `from` and `to`.
The names they had before still work, so older clients keep working;
`methods.list` and this document name only today's (`GuestLegacyNames` in
`GuestMethodSpec.swift` translates them before a request is admitted). An old
name is dropped once it is translated, and when the request also sends the new
name, so it is never refused as an unknown param.

| Before | Today |
| --- | --- |
| `process.spawn`, `POST /v1/process/spawn` | `processes.spawn`, `POST /v1/processes/spawn` |
| `timeout_seconds` (`processes.spawn`), `timeout` (`location.current`, `screen.unlock`, `script.eval`, `ui.wait`, `ui.wait_gone`), `timeout_s` and `poll_s` (`setup.settle`), all in seconds | `timeout_ms`, `poll_ms` in milliseconds; a request that sends both uses the new one |
| `input.swipe {x1, y1, x2, y2}` | `input.swipe {from: [x, y], to: [x, y]}` |
| result `error` of `bootstrap.status`, `homepod.display.state`, `network.resolve`, `script.eval` | `message`; `error` is still sent with the same text |
| result `elapsed_s`, `poll_s`, `timeout_s` of `setup.settle` | `elapsed_ms`, `poll_ms`, `timeout_ms`; the seconds are still sent |
| result `points` of `input.drag` | `count`; `points` is still sent |

## Method discovery

`methods.list` takes no params and answers `{"methods": [...]}`: one object per
method, areas in dispatch order and methods within an area in the order the
catalog above lists them. Each object is `{name, description, params, result, force}`
(plus `force_action` when `force` is not `never`), where `params` is a list of
`{name, type, required, description}` in declaration order (`[]` for none).

`type` is the JSON type the method accepts: `string`, `integer` (a whole JSON
number), `number`, `boolean`, `array` or `object`; `any` when the method takes
more than one JSON type or reads the raw value. `required` is `true` only when
the key's absence alone makes the method fail; a key needed only in some
combinations is `false`. The dispatcher checks neither: `type` and `required`
are advisory (its admission step only filters keys by name), and each handler
keeps its own validation and error messages.

Each object also carries `result`, a list of `{name, type, required, open}`
for the keys the method's reply holds, sorted by name; hidden keys are
omitted, and `open: true` marks an open key. The `result` column of
`VPhoneDaemon/Tests/methods-catalog.tsv` is written by
`run-methods-tests.sh --write-results`, not by hand. `methods.list` is the authority for result shapes, and the
rest of this document does not restate them.

`force` is `"never"`, `"always"`, or `"when:<key>"` (`"when:kill"`), meaning
the method needs `"force": true` only when that param is true. `force` itself
is never listed as a param. The dispatcher enforces it before the method runs
and refuses with `force_required` and the same `Pass force: true to ...` message as before.

`description` (method and param) is one-line prose. `force_action` is the
phrase that completes "Pass force: true to ...", with `<...>` placeholders for
request values, and is present only when `force` is not `never`. A param also
carries `enum`, `default`, `minimum` and `maximum`, each only when the method
declares it; `minimum` and `maximum` are metadata and are not enforced.
`methods.list` is the authority for per-param prose, and this document does not
restate it.

**BREAKING:** a request with a param the method does not list now fails with
`invalid_param` (earlier versions dropped it silently). A client that sent extra
keys must send only listed keys. `force` is always admitted.

### Error object

`error` is `{code, message, hint?}`. BREAKING: `code` strings changed; callers
that matched `invalid_operation` or `invalid_request` must match the codes below.

| Code | Meaning |
| --- | --- |
| `invalid_param` | A param is missing, malformed, out of range, or not declared by the method. |
| `not_found` | The named target (file, app, process, service) or the method does not exist. |
| `unavailable` | The platform, OS or a component cannot do this. |
| `force_required` | A destructive call came without `"force": true`. |
| `permission` | The OS refused for lack of entitlement or access. |
| `invalid_operation` | Any other operation failure. |
| `already_done`, `location_services_off` | Existing codes, unchanged. |

`hint` is one line naming the fix, present only when the error has one (the key
is absent, never null). An unknown param fails with message `Unknown param: a, b`
(at most five names, then ` and N more`) and a hint such as
``Did you mean `x`? Valid params: p, q``; a method with no params says
`This method takes no params`. A missing `force: true` fails with `force_required`,
the usual `Pass force: true to ...` message, and hint
`Confirm with the user, then repeat the call with force: true`. An unknown method
fails with `not_found`, and its hint names the closest method when one is near.
Out-of-range and missing params are `invalid_param` and name the valid values or
range in the message or hint. A handler that used to answer success with a
whole-call `error` key (`device.ioreg`, `display.external.diagnostics`,
`display.external.status`) now throws a coded error.

To add a method, add a case to its area's `<Area>Method` enum
(`GuestAPI+<Area>.swift`) with its `spec`, handle it in that area's switch, and
add its row to `VPhoneDaemon/Tests/methods-catalog.tsv`;
`zsh VPhoneDaemon/Tests/run-methods-tests.sh` fails until all three agree. The
`result` column is generated: after declaring `result:`, run
`zsh VPhoneDaemon/Tests/run-methods-tests.sh --write-results`, which compiles
`MethodsHarness.swift` over the method enums and rewrites only that column.

## Removable system apps and APFS snapshots

These methods trim a guest that will serve as a template; `/v1/health` lists
them as `system_app_removal` and `apfs_snapshots`.

**`apps.remove_system {bundle_ids: [...], backup?: true, respring?: true, force}`**
(`VPhoneDaemon/Daemon/GuestAPI+SystemApps.swift`) removes Apple's removable
apps durably. For each identifier it reads the app's current `bundle_path`
from the live app list (the container UUID changes with every install, so
nothing is cached) and requires a `com.apple.` app whose bundle is
`/private/var/containers/Bundle/Application/<UUID>/<Name>.app`. An app under
`/Applications` or `/System` (Phone, Settings) is refused, as is any other
path shape (`GuestSystemAppPolicy.swift`). Then, in this order:

1. the whole container is cloned to
   `/private/var/db/vphoned/removed-system-apps/<bundle_id>.container` (root
   only, mode 0700, on the Data volume with the bundle containers, so the clone
   shares every block), with `<bundle_id>.manifest.json` beside it
   (`bundle_id`, `container_uuid`, `app`, `container_path`, `removed_at`). If
   the clone fails, a copy that keeps owners, modes, extended attributes and
   flags is made instead; the result's `backup_method` says which. A backup of the same app in the legacy directory (below) is removed
   once the new removal is done. `backup: false` skips this;
2. the app is unregistered from LaunchServices (icli's `unregisterApp`, as
   `apps.unregister`). LaunchServices can list it for a moment longer, and
   icli checks at once, so vphoned looks at the record again every 0.1 s for
   up to 2.5 s before it believes "still lists the app", unregisters once
   more if it is still listed, waits as long again, and only then fails the
   app (`GuestAppUnregistration`);
3. the container is removed recursively, with `SerializedPlaceholder.ipa`,
   `BundleMetadata.plist` and the container metadata.

Unregistering first matters: a registered app whose bundle is missing is
repaired by installd from the placeholder on the next boot
(`Research/Guest/post_setup_signin_and_appstore.md`). SpringBoard restarts once
at the end when anything was removed and `respring` is not false. The result
is per app, under `results`. `status` is `removed`, `absent` (not installed: a no-op that succeeds; a
removal an earlier call left half done, with its backup in place, is finished
instead), `unregistered_stale` (LaunchServices listed a container that is
gone) or `failed`. One app's failure does not stop the others; if any failed,
the call returns error `command_failed` (`error: "remove_incomplete"`) whose
body carries the same fields.

```json
{"method":"apps.remove_system","params":{"bundle_ids":["com.apple.news","com.apple.mobilephone"],"force":true}}
→ error: {"code":"command_failed","message":"1 of 2 apps were not removed; see results","removed":1,"failed":1,
   "results":[{"bundle_id":"com.apple.news","status":"removed","removed":true,"unregistered":true,
               "container":"/private/var/containers/Bundle/Application/6EB8…55A1","app":"News.app",
               "backup":"/private/var/db/vphoned/removed-system-apps/com.apple.news.container","backup_method":"clone"},
              {"bundle_id":"com.apple.mobilephone","status":"failed","removed":false,
               "error":"/Applications/MobilePhone.app is not in a bundle container under /private/var/containers/Bundle/Application; …"}],
   "respring":{"method":"frontboard_relaunch",…}}
```

**`apps.restore_system {bundle_ids?, respring?: true, force}`** moves each
backup container back to the UUID path its manifest names (validated as a
removal is) and registers the app in it with LaunchServices as a deletable
system app (`VPhoneDaemon/Native/vphoned_apps.m`: `registerApplication:`, then
`registerApplicationDictionary:`, then the containerized interface, each read
back). icli's `registerApp`, behind `apps.register`, refuses Apple's apps since
0.7.17. Without `bundle_ids` every backup is restored. An app that is
installed is reported `present` and its backup left alone; a restore that
moved the container but could not register it keeps the manifest, so calling
it again retries the registration. A backup in the backup directory goes back
with `rename(2)` (`restore_method: "rename"`). The first version of this verb
kept backups in `/private/var/mobile/Library/removed-system-apps`, on the User
volume, where `rename(2)` answers EXDEV; a backup found there (`legacy: true`;
the new directory is searched first) is copied back with owners, modes,
extended attributes and flags to a staging name beside the destination, renamed
into place and then removed (`restore_method: "copy"`; `warning` if the legacy
copy could not be removed). Results mirror the removal (`status` `restored`,
`present` or `failed`; `error: "restore_incomplete"` when any
failed). **`apps.removed_system`** lists the backups in both directories;
`other` and `legacy_other` name entries without a bundle
identifier, such as `News.container` backups made by hand before this verb
existed.

**`apfs.snapshots {mount?: "/"}`** lists snapshots with
`fs_snapshot_list` (`VPhoneDaemon/Native/vphoned_apfs.m`).
**`apfs.snapshot.delete {mount?: "/", name? | prefix?, force}`** deletes with
`fs_snapshot_delete` only snapshots named `orig-fs.disabled.rn-*`, the sealed
update snapshot CFW install renamed (`GuestSnapshotPolicy.swift`). A `name` or
`prefix` that does not start with that is refused, `com.apple.os.update-*`
included; with neither, every `orig-fs.disabled.rn-*` snapshot is selected.
A selection that matches nothing succeeds with nothing deleted, and a snapshot
already gone (ENOENT) is listed under `already_deleted`. A refusal from the
kernel stops the call: EINVAL and ENOTSUP are invalid requests; EPERM or
EACCES (`reason: "not_permitted"`: vphoned is not root or lacks
`com.apple.private.vfs.snapshot`; `com.apple.developer.vfs.snapshot` alone is
refused), EBUSY (`reason: "busy"`, `retryable:
true`: mounted, or APFS is still merging an earlier deletion) and anything
else return `command_failed` with `reason`, `retryable`, `errno`, `snapshot`
and the `before`/`deleted`/`after` listings. Why and when to call it:
`Research/Guest/template_snapshot_deletion.md`.

```json
{"method":"apfs.snapshot.delete","params":{"force":true}}
→ {"mount":"/","before":["orig-fs.disabled.rn-4EC2…ECB9"],"deleted":["orig-fs.disabled.rn-4EC2…ECB9"],
   "already_deleted":[],"after":[],"remaining":[]}
```

The path, identifier, manifest, snapshot-name and errno rules, and the
`fs_snapshot_list` batch parser, are checked on the Mac without a guest:

```sh
VPhoneDaemon/Tests/run-system-maintenance-tests.sh
```

## Nested accessibility snapshots

`ui.tree` (alias `accessibility.tree`) keeps its existing flat result unless
the RPC params contain `"nested": true`. `nested` must be a JSON boolean.
For example:

```json
{"method":"ui.tree","params":{"nested":true,"max_elements":500,"max_depth":32,"timeout_ms":5000}}
```

Nested snapshots accept only integer bounds: `max_elements` defaults to 500
(1–2000), `max_depth` to 32 (1–32, with the root at depth 0), and `timeout_ms`
to 5000 (100–10000). They preserve structural nodes: omit `visible_only` and
`limit`, and do not enable `clickable_only`; these filters are rejected.
The daemon verifies the same foreground application and PID before and after
the snapshot. A changed or unverifiable foreground returns an operation error.

The native walker starts from that application's AX root and reads immediate
children through private iOS attribute 5001. Attribute 5002 independently
checks each child's parent; labels, frames and visible/explorer arrays do not
establish relationships. The result contains `source: "ax"`, `format: "nested"`,
`relationship_source`, `roots`, and a unique-node `count`. Each node has a
snapshot-local `id`, `label`, `identifier`, `role`, `frame` (or null), `depth`,
`children`, `children_status`, `parent_verified`, and `query_errors`.
Repeated nodes use `ref`; `cycle` distinguishes an active ancestor from a
shared node. IDs do not persist between snapshots. `action_eligible: false`
marks the snapshot as diagnostic; its IDs are not tap selectors.

Inspect `status` (`complete`, `partial`, or `unavailable`), `truncated`, and
`truncation_reasons` before consuming the tree. Element, depth, query and time
limits produce partial results; the query budget is `max_elements * 8`.
`limits`, `queries`, `elapsed_ms`, and `parent_checks` (verified, mismatch,
unavailable) expose the walk's bounds and relationship checks. Per-node errors
include the attribute number and native error code; optional text or frame
attributes can be unavailable even when the structural walk is complete.
`symbols`, `switches_before`, and `switches_after_restore` expose native API
availability and accessibility switch restoration; `native_exception` is
included if a native exception prevented the snapshot. `foreground_before`,
`foreground_after`, and `runtime` identify the verified app and serving daemon.

`readiness` reports `switches_enabled_for_invocation`, `retry_attempted`,
`retry_resolved`, `wait_ms`, `max_wait_ms`, and `initial_query_errors`.
Only an invocation that newly enables an AX switch may retry the first root
label query after error -25215 with no value. It waits once for 400 ms only
when more than 400 ms remain, sharing the original deadline and query budget.
Resolved initial errors stay in `readiness.initial_query_errors`; child errors
do not trigger this retry. Attribute calls request at most a 100 ms messaging
timeout, but private API calls can exceed it if the OS does not honor it.

This is an opt-in diagnostic path using private iOS AX symbols and attribute
numbers, whose availability and behavior can change between OS releases.
Partial checks remain necessary on each snapshot. Run the native walker tests
from the checkout on a Mac with Xcode tools:

```sh
VPhoneDaemon/Tests/run-hierarchy-tests.sh
```

The runner builds in a temporary directory, checks injected child/parent links,
cycles, malformed values, limits, timeout failures and readiness recovery,
prints native coverage, and removes its outputs. The script also accepts an
absolute invocation path from any working directory. It does not require a guest;
these tests do not establish compatibility with every iOS build.

## Element actions and accessibility settings

### Home Screen and the element methods

The `ui.element.*` methods (`executeElement` in `GuestAPI+Element.swift`) find
one element in the verified foreground application by `text`, `identifier`,
`role` or a nested-tree `path`, then read it or act on it: `activate` performs
the named accessibility action, `focus` moves the assistive-technology cursor,
`set_value` writes the value and `attributes` reads it. `methods.list` defines
the params and results. An `action` name the guest does not know is an
`invalid_param` error on the wire whose message lists the known actions.

At the Home Screen the foreground is SpringBoard, not an app, and IcliKit's own
element helper needs a verified frontmost app. The flat `ui.*` reads and
`ui.element_at` therefore take a daemon-side path: `readSemanticElements` has a
SpringBoard branch that calls `vp_icli_ax_elements` and `vp_icli_ax_element_at`
in `Native/vphoned_icli_ax.m`, thin wrappers over the `icli_ax_elements_json`
and `icli_ax_element_at_json` symbols that IcliKit already links, against
SpringBoard's pid. Observed on a live iOS 27.0.1 guest at the Home Screen
(after a hardware `home` key): `apps.foreground` reports
`com.apple.springboard` with `verified: false`, and the flat `ui.tree` and
`ui.element_at` answer from the Home Screen where they used to fail with
`unavailable`.

### AX attribute and action ids

Probed on the same iOS 27.0.1 guest against Settings with a throwaway tool
calling `AXUIElementCopyAttributeValue`, `AXUIElementSetAttributeValue` and
`AXUIElementPerformAction` with numeric ids (the ids are `AXElement`'s own
getters in AXRuntime, read from their disassembly, then confirmed live):

| Id | Kind | Meaning | Live result |
| --- | --- | --- | --- |
| 2001 | attribute | label (`AXElement.label`) | string, e.g. `Airplane Mode` |
| 2004 | attribute | traits bitmask; enabled is bit `0x100` (NotEnabled) clear | Airplane row `0x20000200000041` (enabled); the disabled Wi-Fi toggle has `0x100` set and `ui.tree` reports `enabled:false` |
| 2006 | attribute | value (getter and setter) | set `vptest` on the Search field, read back `vptest` |
| 2010 | action | activate (`AXElement _performActivate`) | `perform 2010` on the Bluetooth row returned 0 and opened the Bluetooth page; -25200 (unsupported) on the Search field |
| 2018 | attribute | focused: read for the state, set with `{focused:1, assistiveTech:"UIAccessibilityNotificationVoiceOverIdentifier"}`; `focused:0` clears | Search field (`UISearchBarTextField`) and a `UISwitch` read 0, then 1 after the set, then 0 after clearing; vphoned's existing entitlements, VoiceOver off (and on for the switch) |

Other ids seen: 2085 is `speakThisString`, not the label; 2094 is
`isNativeFocused` (reads 0); `perform` 2044 (`setNativeFocus`) returns -25200.
There is no enabled attribute: `AXElement` has no enabled getter.

Set-focus. AXRuntime's `-[AXElement setAssistiveTechFocused:]` sends only
`{focused:1}`. The app's handler (`_iosAccessibilitySetValue:forAttribute:` ->
`_accessibilityHandleATFocused:assistiveTech:`) needs the assistive technology
identifier: without the `assistiveTech` key it does nothing with VoiceOver off,
and with VoiceOver on it raises `-[NSDictionary setObject:forKeyedSubscript:]:
key cannot be nil` and Settings aborts (Preferences .ips, SIGABRT; a raw set
returns -25204 then -25215 as the app dies). It is not an entitlement
failure: AXRuntime's only entitlement string is `com.apple.accessibility.api`,
which vphoned has, and adding `com.apple.accessibility.voiceover` (the one extra
entitlement `vot` carries) changed nothing. With the key, using vphoned's
existing entitlements and VoiceOver off, the Search field (`UISearchBarTextField`)
read back 2018 = 1 and, after `{focused:0, assistiveTech:...}`, 0; with VoiceOver
on a `UISwitch` did the same and Settings stayed up. The state persists in the
app after the caller exits. SwiftUI rows (Bluetooth) accept the call (return 0)
but 2018 stays 0, with or without VoiceOver. 2094 (`isNativeFocused`) stays 0 and
the field's keyboard focus (traits `0x200000`) does not change: 2018 is the
assistive-technology cursor, not first responder. The set is ignored by SwiftUI
rows and works on UIKit views. VoiceOver was enabled with
`_AXSVoiceOverTouchSetEnabled(true)` for some runs and restored to 0, read
back 0.

`perform` of 2007-2013, 2017, 2019-2021 on the Search field returns -25200
(unsupported, 2010 included) and 2014-2016, 2018 and 2022 return 0 with no
change in traits or value. The only path found that gives a text field keyboard
focus is the tap `ui.tap_element` already sends: traits gain `0x200000`.

Keyboard focus of a text field shows in traits bit `0x200000` (`ui.tree`
traits `0x2200040400` unfocused, `0x2200240400` focused); no 2000-3100 boolean
attribute changes with it.

### Accessibility settings symbols

Each feature of `accessibility.get`/`accessibility.set` maps to a getter and a
setter exported by `/usr/lib/libAccessibility.dylib`. Resolved with `dlsym` and
exercised on a live iOS 27.0.1 guest with a throwaway arm64 tool (pushed with
`push`, run through the machine socket's `shell` request): each setter flipped
the value, the getter read the new value back, the setter restored the original
and the getter read the original again. Bool setters take a `Boolean`.

| Feature | Getter | Setter | Guest round trip |
| --- | --- | --- | --- |
| `voiceover` | `_AXSVoiceOverTouchEnabled` | `_AXSVoiceOverTouchSetEnabled` | 0 -> 1 -> 0 |
| `assistive_touch` | `_AXSAssistiveTouchEnabled` | `_AXSAssistiveTouchSetEnabled` | 0 -> 1 -> 0 |
| `switch_control` | `_AXSAssistiveTouchScannerEnabled` | `_AXSAssistiveTouchScannerSetEnabled` | 0 -> 1 -> 0 |
| `reduce_motion` | `_AXSReduceMotionEnabled` | `_AXSSetReduceMotionEnabled` | 0 -> 1 -> 0 |
| `full_keyboard_access` | `_AXSFullKeyboardAccessEnabled` | `_AXSFullKeyboardAccessSetEnabled` | 0 -> 1 -> 0 |
| `text_size` | `_AXSCopyPreferredContentSizeCategoryName` (returns a +1 `CFString`) | `_AXSSetPreferredContentSizeCategoryName` (takes a `CFString`) | unset -> `UICTContentSizeCategoryXXXL` -> `UICTContentSizeCategoryL` |

All six pairs resolve on this guest, so none is marked unavailable. The text size
getter returns NULL on a guest whose size was never set (the state of this guest
before the test); passing NULL to the setter returns it to that unset state.
The probe returned the guest to its starting values.

`accessibility.get` reads one `feature`, or all six when it is omitted, and
`accessibility.set` changes one persistently; `methods.list` defines the
params and results. `text_size` reports `l` when the getter returns NULL
(never set).

`accessibility.set` calls the setter, reads the value back, waits 2 seconds
and reads it again, so it takes at least 2 s and under 3 s while holding the
interface lock. It succeeds only when the second read equals the requested
value. When the guest reverted the setting it fails
`unavailable` and the message carries the settled value; for `text_size` the
settled value is mapped as in `get` (NULL is `l`; an unmapped name fails
`unavailable` with the raw name in the message).

Setting `voiceover` or `switch_control` to true first writes the feature's
first-use confirmation preference as `mobile` (`VoiceOverTouchUsageConfirmed`
in `com.apple.Accessibility`; `AXSAssistiveTouchSwitchUsageConfirmedPreference`
in `com.apple.AssistiveTouch`), as if the user had pressed OK on the SpringBoard
alert, so no alert appears and the setting holds. Without it the guest shows
the alert and turns the setting back off. The write happens only after the
feature is confirmed available, and it persists after the feature is disabled.

## Environment and identity updates

The environment update keeps `launchdhook-vphone.dylib`,
`SystemHook-vphone.dylib`, `libvcamcaptured.dylib` and `libcamfix.dylib` in
`/usr/lib` in step with the host bundle. After each connection the VM
process compares the guest's hashes with `Contents/Resources/guest-resources`,
uploads the libraries that differ to the staging directory
(`/var/root/Library/Caches/vphone-environment`) and calls
`environment.install`. vphoned accepts only those four names and checks each
SHA-256. When `/` is mounted read-only it runs `/sbin/mount -u -w /`, copies
each library beside its destination, renames it into place with mode 0755
and owner root, and tries `/sbin/mount -u -r /` again. An APFS guest can reject
that live read-only remount; in that case the install still reports success
with `reboot_required: true` and `root_read_only: false`. The reboot restores
the intended root state for jailbreak detection. It stops a running
`cameracaptured` when a camera hook or SystemHook changed, so the next
camera client loads the new hook. `reboot_required` is true when the launchd hook
changed: launchd keeps the copy it mapped at boot.

The profile UDID methods drive `libmisfix.dylib`'s MobileGestalt interpose in
misagent, installd, lockdownd and remoted, and the USB serial string
(`Research/Guest/xcode_install_signature_gate.md`). The hook reads
`UniqueDeviceID` from the first of `/var/db/vphone/misfix.plist` and
`/usr/lib/libmisfix.plist` that exists. vphoned owns the first: `udid.set`
stores the string exactly as sent, with no format check, so the API and
`vphone.sock`'s `rpc` verb can try unusual values; `udid.clear` removes the key
but keeps the file, so a value in the `/usr/lib` copy cannot take over. The file
is written as a binary plist in one rename and read back, then vphoned sends
SIGKILL to misagent, installd, lockdownd and remoted (remoted outlives
SIGTERM), sets the USB serial to the UDID without its hyphen (the guest's own
for `clear`) and takes the USB device off the bus and back. That relaunches
remoted and makes usbmuxd, lockdown clients and CoreDevice read the identity
again; `idevice_id` lists the new UDID within seconds. The guest does not
restart. vphoned reapplies a configured UDID to the USB serial at every boot,
once the USB device exists. A new UDID is a new device to the host: the guest
asks to trust the computer again, and keeps one pair record per host, so
switching back needs trusting again too. The VM window's Device › UDID › Set… is stricter than the API: it
accepts only 8 and 16 hex digits joined by a hyphen (sent upper-case) or 40 hex
digits (sent lower-case).

`location.set` and `location.current` first check
`CLLocationManager.locationServicesEnabled()`. With the guest's Location
Services switch off they fail with the code `location_services_off`, since
locationd then gives no client a location, the simulated one included. The
switch is turned on by Setup Assistant's Location Services pane, so a guest
whose Setup Assistant was skipped has it off. `location.services` reads the
switch (`{enabled}`) and, with `enabled`, sets it through
`+[CLLocationManager setLocationServicesEnabled:]` (entitlement
`com.apple.locationd.authorizeapplications`), polls up to 2 s for the state to
reach the request, and returns it; otherwise it fails with `operation_failed`.

Past that check, `location.set` is IcliKit's `simulateLocation`: it sends locationd's
`CLSimulationManager` the sequence Xcode uses (`stopLocationSimulation`,
`clearSimulatedLocations`, `appendSimulatedLocation:`, `flush`,
`startLocationSimulation`). locationd sends no reply and silently ignores a
client without `com.apple.locationd.simulation`, so success is decided by a
read-back: vphoned opens a `CLLocationManager` with
`initWithEffectiveBundlePath:` on the first authorized System Services bundle
(`SystemCustomization`, `TimeZone`, `CompassCalibration`), then waits up to 5 s
for a fix stamped no earlier than one second before the read, within 1e-7° of
the requested coordinate. The fix must be `fresh` and
`sourceInformation.isSimulatedBySoftware`; otherwise vphoned clears the
simulation and returns `unavailable` (`no location within 5 s`, or `locationd
did not apply the simulated location`). The reply is `simulating: true` plus
the fix that was read back. `location.clear` stops the simulation and polls for
up to 6 s until locationd stops reporting a fresh simulated fix.
`location.current` reads the same way with the caller's `timeout_ms` (default 10000; above 0, at most 300000) and reports
`fresh` and `simulated` as CoreLocation gives them. The read-back needs
locationd to deliver a fused fix. The 2.0.4 guest in
`Research/Guest/location_simulation_26_4_failure.md` never got one; that build
had the hv_vmm_present concealment on, under which bluetoothd crash-loops and
locationd blocks on it (issue #438). `standard` no longer enables it.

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
second after it exits, not the default ten, and `ProcessType` to
`Interactive` so boot-time CPU and I/O throttling does not apply. A pipe
makes the worker exit if launchd kills the proxy, so the old worker cannot
retain the ports after launchd starts a replacement. The worker writes
`vphoned: the proxy is gone; worker exiting` to the log as it goes.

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

## Device pose

`display.posture` sets a foldable guest's pose (iPhone Duo). The virtual
hinge (`system-backboardd-cfw-hinge`, `libvphonehinge.dylib` in backboardd)
publishes Apple's VM host controls, primary usage `0xFF61` / `0x5B`, and sends
the angle and device orientation as `hinge-slider-control` and
`orientation-picker-control` dictionaries. With the foldable's own
`product-id` in the device tree (`preboot-cfw-devicetree_foldable_product_id`)
CoreMotion has the foldable's capabilities, locationd's device-state relay
turns those dictionaries into the hinge-angle and device-state services
(`CoreMotion_DeviceStateRelay_Crane` `0xFF0C/0x21`, `_DeviceState`
`0xFF0C/0x22`), and SpringBoard reads its pose — angle, hinge state, each
panel's orientation — from CoreMotion as on a device; CoreDevice's
`hingeAngle` stream reads the same manager. Opening a closed guest lights the
screen first (`SBSUndimScreen`, the side button when SpringBoard refuses it):
SpringBoard's pose provider publishes a moving pose only on display frames.

On a guest whose CoreMotion lacks the capability, vphoned instead sets
SpringBoard's test-automation override
(`-[SBSTestAutomationService setDevicePoseOverride:]`, entitlement
`com.apple.springboard.testautomation`), whose server builds a synthetic
magic pose and derives the angle from the hinge state (0, 0, 90, 180 and 180
degrees for states 0–4). The reply's `source` says which: `coremotion` or
`test-automation`. `display.pose` reads SpringBoard's snapshot of the pose,
which follows turns and folds in both cases (27.1 and 27.2, 2026-12-23).

On the iPhone Duo (iPhone19,4) the fold display patch
(`system-springboard-cfw-fold_display`) publishes the inner panel as a second
display, and SpringBoard picks the posture policy from the pose itself:
`FoldingDual` open, `FullyClosed` closed. `display.rotation` turns a
foldable guest, also one that was never folded, through the same channel:
it sends the device orientation that gives the lit panel the requested
interface orientation (cover: 0 portrait, 90 landscape-right, 180
upside-down, 270 landscape-left; inner panel, mounted a quarter turn from the
cover: 0 landscape-left, 90 portrait, 180 landscape-right, 270 upside-down)
and reads the interface back. The hinge hands the relay only an orientation
that is new to it, and keeps the last one over a restart, while the relay
starts at portrait again; so when the hinge already names the wanted side and
the pose does not, vphoned gives it the pose's first. The host controls' orientation picker has no
upside-down, so with CoreMotion the cover's 180 and the inner panel's 270 are
refused. With the override, a turn that does not land gets the old pose
orientation back, since SpringBoard keeps a refused one and later folds carry
it, and partially open the request is refused, because the override means 90°
there and slides the fold toward the cover. The accelerometer and the
AssistiveTouch rotation other iPhones use do not turn a foldable's panels.

Without CoreMotion's relay a `position` request is a fold that SpringBoard
runs the way Apple's `suiatool swap` does (with the relay the virtual hinge
sweeps and SpringBoard folds from the hinge): vphoned calls
`-[SBSDisplayToolService swapDisplayWithSettings:completion:]` with the
position as an absolute hinge target (0 closed, 1 open flat), the duration
(−1 the per-direction default, measured 0.391 s opening and 0.420 s
closing) and the profile (none, fade 1, continuous 2), and waits for the
reply that comes once the swap has finished. SpringBoard
(`SBDisplayToolServiceCoordinator`) takes a 10 s test lock that ignores the
hinge, sweeps its own hinge pose from the current angle, and swaps displays
when the sweep crosses the boundary, with the transition style, lock screen
and backlight handling of a real fold (`book` from closed swaps to the inner
panel; `book` from open does not). The swap keeps the device orientation
unless `orientation` is given. vphoned then sets only the virtual hinge to
the end angle and leaves the override alone: the override reaches
SpringBoard even under the test lock and stands for 0, 90 or 180 degrees
only, so setting it after a `book` sweep (100 degrees) slid the pose to 90
and started a transition toward the cover. SpringBoard does not return to
the old override when the lock ends, and applies the next override against
its current pose, so a later `hinge` request lands even when its value
equals the old one. `display.pose` does not follow SpringBoard's own sweeps
(it kept reading `open-flat` after a sweep to closed), so the posture
replayed after a SpringBoard restart takes its hinge state from a completed
sweep's request. The server checks for
`com.apple.springboard.sbdisplay.service`, which vphoned carries; a client
without it is logged as having insufficient authorization and never
answered. On a guest without the service (or one that does not answer
within 10 s plus the duration) the virtual hinge sweeps and the override
jumps, as before. Verified 2026-10-29 on iPhone19,4 27.1 (24A94425).

Posture requests run one at a time. SpringBoard answers a swap it refuses
("system is not idle") at once and exactly like a finished one, so a reply
under 0.3 s for a sweep that had to move is treated as a refusal and retried
every 0.25 s until 10 s plus the duration have passed; then the request
fails with "SpringBoard kept refusing the fold". The virtual hinge takes the
target angle as SpringBoard's sweep starts, and the old angle again if the
fold does not run: Xcode's DeviceHub reads it and, with the old angle
lingering through the sweep, sent its slider back there. DeviceHub's own fold
and orientation controls arrive in the guest as vendor-defined HID events,
and vphoned runs them through this request on an iPhone Duo; with the relay
locationd takes them itself and the virtual hinge follows each slider value (see
`Guest/devicehub_screen_viewing.md`, "iPhone Duo: the fold").

| Param | Values |
| --- | --- |
| `hinge` (required) | `ambiguous` 0, `closed` 1, `partially-open` 2, `open-flat` 3, `open` 4 |
| `orientation` | `ambiguous` 0, `portrait` 1 (default), `upside-down` 2, `landscape-left` 3, `landscape-right` 4, `face-up` 5, `face-down` 6 |
| `tabletop` | 0–10 (default 0, ambiguous) |
| `angle` | 0–180 (default: the hinge state's angle; partially open is book, 100°) |
| `position` | `closed` 0°, `book` ~100°, `open` 180°, or a fraction 0–1 — Apple's three screen states; requests a sweep |
| `duration` | sweep seconds; default the per-direction hand-fold time (opening faster), 0 instant |
| `profile` | `continuous` or `fade`, the two profiles suiatool names; default SpringBoard's own |

The reply echoes the numeric values, the published `angle`, `source`, and
`hinge_hid` (`applied`, `provider_running`, `provider`) describing the
virtual hinge service, so a host can tell a live sensor from an absent one.
For a `position` it carries `sweep` (`duration_ms` as requested, −1 the
default; `profile`; `completed`, true when SpringBoard ran the fold and has
finished it, so the host settles its chrome at once). With CoreMotion the
hinge is the pose, so a hinge that did not take the request fails it;
`tabletop` is CoreMotion's to compute and comes back null. With the override,
a refused override fails the request and a missing hinge provider does not.
The hinge's stored angle and orientation survive a reboot and the provider
hands them to the relay when it enumerates; the override is state of the
running SpringBoard, gone with it at shutdown. The VM sub-type's own
restore path (`preboot-cfw-devicetree_foldable_vm_subtype`) does not stand
in on a single display: its `SBFDevicePoseLastKnown*` defaults are written
on display-mode transitions, which one display never makes (measured
2026-10-25: they stay zero), so on a guest without CoreMotion's capability
vphoned re-applies the saved posture over the boot itself (`GuestFoldPose`
in the daemon: a bounded ladder of pose and hinge applications across
SpringBoard's first 90 s; only a guest whose hinge was configured is
touched).

The VM window's Features › Motion Sensors › Fold Posture… panel (capability
`device_pose`) is the host-side driver: a Closed / Book / Open picker with a
sweep duration, sending `position` and showing the reply's angle, hinge
state and provider status. A successful posture also publishes the settled
angle on `VPhoneGuestControl.foldAngle` (reset on disconnect), and the VM
window folds its own chrome with it — an opaque spine band grows from the
center by 1 − cos((180−θ)/2) of the display's width, animated over the
reply's sweep duration; the guest's pixels are never scaled, host-side
visualization only. On a Duo guest the posture is also persisted beside
config.plist (`display-posture.plist`), and the next start sizes the real
panel from it — closed on the outer display, open and book on the inner
(2034×2853); the host refuses runtime display resizing, so the restart is
what changes the guest's screen size for real.

### `device.input_devices` (read-only)

Returns HID event-service count and whitelisted product/usage/display-geometry
properties, plus up to4096 bytes per available report descriptor as base64.
No HID event is dispatched. `available=false` reports missing native APIs or
failure to create the read client. Absent properties are omitted; their absence
does not establish a zero range. Service metadata is not a touch-hit receipt.

### iPhone pointer forwarding opt-in (local extension, 2026-10-29)

An iPhone guest can explicitly advertise `pointer_scroll` and `pointer_buttons`
by setting the mobile-user preference through RPC:

```text
settings.set {"domain":"com.vphone.vphoned","key":"iPhonePointerEnabled","type":"bool","value":true}
```

The preference is read by each health response; the VM window picks up the
capabilities on its next health probe without a restart. It persists across
boots. False, deletion, or a non-boolean value restores the default iPhone
behavior. iPads remain enabled by default; other products do not opt in.
Advertising support does not capture the mouse. Device → Input → Capture Mouse is
off for every new window, is never enabled by clicking the display, and is
not persisted. It forwards relative mouse movement, buttons and native scroll
only after explicit menu activation. Control–Option–M or Release Mouse in the
same place releases it, as does losing window focus or closing the window. The
Mac cursor is re-associated on release and any held guest pointer buttons are
released. Trackpad-to-touch replay remains a separate setting. Outside
capture, an iPad's pointer follows the mouse in Device → Input → Mouse Over Display →
Guest Pointer (the default); an opted-in iPhone's does not. See
`Research/Guest/trackpad_gesture_mapping.md`.
This only advertises the capabilities; it does not enable AssistiveTouch.
While AssistiveTouch is off or unreadable, `input.pointer` and `input.scroll`
answer `unavailable` with or without the opt-in; turn it on with
`accessibility.set {"feature":"assistive_touch","value":true}`. The inner Duo
display's pointer mapping is not established by this opt-in.

### Optional Duo external display (local extension, 2026-10-29)

The existing Duo display component supports one connected external monitor,
disabled at boot. Only these pixel dimensions are accepted: 1920x1080 and
3840x2160. Other dimensions fail before changing the active configuration.

| Method | Parameters and behaviour |
| --- | --- |
| `display.external.status` | No parameters. |
| `display.external.configure` | `enabled: Bool`; enabling also requires supported integer `width` and `height`. Waits up to five seconds for a matching acknowledgement. |
| `display.external.frame` | No parameters; a JPEG captured from the selected external display. Requires a connected monitor. |
| `display.external.diagnostics` | No parameters; read-only SpringBoard display-source, root-scene and policy snapshot, with up to five seconds for generation. |

Example: `display.external.configure {"enabled":true,"width":3840,"height":2160}`.
Disconnect with `display.external.configure {"enabled":false}`. This component
is currently installed only on Duo guests. Native guest policy and each app
control external scene or mirroring behavior; the frame is not a phone screenshot.

Device → Display → External Display offers the same two modes and Disconnect. Closing
the preview disconnects it. The output-only host window requests one JPEG at a
time, targeting 60 Hz with actual throughput dependent on rendering, encoding,
transfer and decoding. Resolution switching and reconnecting work at runtime;
neither requires a VM reboot.
