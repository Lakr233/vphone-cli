[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Access control and host screen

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
