# Virtual external monitor prototype (2026-10-29)

Scope: one optional external monitor on the existing iPhone-Duo guest. Only
1920x1080 and 3840x2160 are accepted. No test app, firmware download, host
security change or additional paravirtual GPU port is involved.

The existing FoldDisplay injection prepares two named, disabled, untagged
`CAWindowServerVirtualDisplay` objects during backboardd display detection,
before SpringBoard starts. An explicit request enables only the selected slot;
disconnect disables both without destroying their stable identities.
The window server describes both to every process as wireless displays (type 2,
so external), at 1x for 1080p and 2x for 4K; see "Every process sees an external
display" below. backboardd and SpringBoard also take them as cloning-capable.
The render display receives the runtime-resolved AirPlay connection tag, which
gives ordinary clients a native `AirPlay` display identity.
After configuration, SpringBoard refreshes the existing external CADisplay
objects with their native `update` method, inactive slot first and active slot
on the next main-queue turn, so existing monitor observers see reconnections.
SpringBoard and applications choose their native mirroring/external-scene
behavior; the host does not substitute a copy of the phone's screenshot.
The existing Duo hooks now match the recorded inner display identity rather
than every non-Main display, including status-bar provider and idiom handling.

Configuration uses an atomic request plist, Darwin notification, and a matching
nonce in the backboardd response. A stale request is not applied at boot.
`display.external.configure {enabled,width?,height?}` waits up to five seconds
for acknowledgement. `display.external.status` returns component state;
`display.external.frame` captures only the named external display via the
existing CARenderServerRenderDisplay/IOSurface mechanism and encodes a JPEG.
The display component is currently installed only for the Duo, alongside the
existing FoldDisplay support; other products are outside this prototype.

Device → Display → External Display offers Connect 1080p, Connect 4K, and
Disconnect. Only a Duo's menu has it.
The host preview window requests one frame at a time, targets the monitor's
60 Hz refresh, and cannot build a queue of stale frames. Actual presentation
rate depends on guest rendering, JPEG encoding, transfer, and host decoding;
this is not a native VZ scanout. Closing the preview requests disconnection.
The preview currently carries output only, not external pointer/touch input.

Runtime validation and any classification changes are recorded below.

First runtime: the render server created both requested resolutions and the
host preview opened, but output was black. Broadcasts was foreground and is
known by its author (the user) to support external displays. FBSDisplayMonitor
showed the monitor's source disconnected with no raw configuration; CADisplay
tag was zero. This matches the documented FrontBoard source gate in
`iphone_duo_bringup.md`: non-always-connected sources with tag zero lose their
raw configuration. A local probe confirmed the initializer's supported keys
contain geometry/timing/pixel-format options, not a display-type override.
The correction reuses the existing guest-resolved unknown connection tag
before enabling the display. Runtime publication results follow below.

The unknown tag restored the raw configuration but left ordinary clients
with a disconnected Unknown identity. A separate diagnostic process then
constructed FBSDisplayConfigurations with isolated CADisplay getter overrides:
for native virtual type 3, tag 4 produced AirPlay[9-1], tag 65536 produced
Unknown[9-1], and tag 32 produced Car[9-1]. Types 1 and 2 did not change these
tag-derived roles. The next build therefore resolves the `AirPlay` tag by name
through NSStringFromBKSDisplayTags, and uses the wireless/external adapter.
That intermediate implementation removed the display after disabling it;
the final stable-slot implementation below retains both render objects.
This changes guest display classification only; no network AirPlay receiver,
Apple Account, pairing, or host security setting is added.

The AirPlay tag did produce a connected source in newly initialized FBS
monitors, including one inspected inside Broadcasts through its existing
Xcode debugger. Broadcasts still had only its normal application scene;
UIScreen.screens contained the cover and inner panel, with no external screen.
The installed app's manifest declares ExternalDisplay and its preference is
at the enabled default. airplayd, replayd and mediaremoted were enabled and
running; avconferenced was enabled/loaded and idle. None of those jobs was
trimmed. The standalone unentitled scene-count probe returned zero despite
Xcode proving one app scene; do not use that count as authoritative evidence.

A read-only SpringBoard snapshot exposed the inventory boundary: its existing
FBDisplayManager had only sources 1–7, even after the newly created 4K monitor
was visible to new monitors. No external root scene existed. This matches the
historic render-display bring-up notes: a newly initialized monitor sees late
render objects, while the existing SpringBoard monitor misses their discovery.

The next implementation declares two disabled, untagged software render nodes
(1080p and 4K) during backboardd's display detection, after the inner node and
before SpringBoard starts. Only the chosen node receives the AirPlay connection
tag and enabled state. Disconnect clears its tag and disables it; it does not
destroy the stable render object. This keeps a single connected external
monitor while allowing both supported resolutions through native connection
changes. Captures use the selected node's exact name from component status.
`display.external.diagnostics` snapshots SpringBoard's monitor, root scenes,
scene manager and relevant policy metadata without changing them. Its initial
one-second wait was shorter than first-use snapshot generation; the wait is
now five seconds. Snapshot files remain under the existing guest cache folder.

Stable-slot runtime (d92ee395): the first 4K connection produced a native
SBUIWindowSceneSessionRoleNonInteractiveDisplay root and Broadcasts' actual
external artwork/title UI. The user confirmed seeing the external display;
the captured image is 3840x2160. Native disconnect removed the external root
and marked both sources disconnected. Unsupported 1280x720 was rejected while
leaving the active 4K configuration unchanged.

Reconnection exposed a cache boundary: CADisplay in a fresh client showed the
requested AirPlay tag, but SpringBoard's existing sources stayed disconnected.
The next build explicitly updates the two existing external CADisplay objects
in SpringBoard after a configure notification. `-[CADisplay update]` is verified
as v16@0:8; it refreshes those objects and their native KVO observers. Other
displays and the cached object array are untouched. The inactive slot is updated
first and the active slot on the next main-queue turn. Both slots are explicitly
untagged/disabled before choosing the active one, and initialization explicitly
sets tag zero. This replaces reliance on hardware-driven display-cache refresh
that these virtual render objects do not provide.

Final validation (`2.14.0-local.b0297e92`): boot status was disabled. Broadcasts
produced its native external artwork/title UI at 1920x1080, switched live to
3840x2160, and produced the same native UI after disconnect/reconnect at 4K.
SpringBoard diagnostics contained zero external root scenes while disconnected
and one after reconnect. The 4K native configuration uses 1920x1080 points at
2x. Captures and diagnostics are retained in the workspace's
`.vphone-setup/external-display/final-*` files. The user confirmed visible
external output. No app source changes, test app, or service untrimming was
needed for this fix.

## Every process sees an external display (2026-12-23)

Up to 3.3.1 connecting the display on iOS 27.2 aborted `contextstored`, four times
within 15 seconds, until launchd left it down:

```
*** Assertion failure in SBSExternalDisplayLayout.m:29
Invalid parameter not satisfying: [identity isExternal]
```

The way there: FrontBoard's display source reports the connection to every observer
in every process. In `contextstored` that is UsageTracking's
`-[USApplicationUsageMonitor displayMonitor:didConnectIdentity:withConfiguration:]`,
which asks for the layout of each display that connects. `isExternal` of an
`FBSDisplayIdentity` is `-[CADisplay isExternal]` at its creation, and that is
nothing but display type 1 or 2.

A `CAWindowServerVirtualDisplay` is type 3. The overrides of `CADisplay` that made
ours type 2 were installed in backboardd and SpringBoard only, so the same display
read differently (iOS 27.2, 4K connected):

| | `displayType` | `isExternal` | `pointScale` |
|---|---|---|---|
| SpringBoard, with the overrides | 2 | yes | 2 |
| vphoned, an ordinary process | 3 | no | 1 |

The overrides of type, scale and `isExternal` are gone. backboardd writes the type
into the window server's display, as it does for the inner panel
(`vpPublishRenderDisplay`, `FoldDisplayBackboard.m`), and publishes the scale through
`-[CADisplay setDisplayProperties:]`, once the render server runs and long before a
display can be connected. Every client copies both with the display's description. The
display keeps type 2 while it is disconnected; without a tag FrontBoard does not list
it. If the type could not be written, a request to connect is refused with a reason.

One override stays, `isCloningSupported` in backboardd and SpringBoard: a method of the
server's display answers it, not a value that could be written.

QuartzCore 27.2 treats type 2 differently from type 3 in two places: display timings
can be read, and a mirror of another virtual display in an HDR mode is marked. This
display is neither a mirror nor HDR.

`make -C VPhoneGuestComponents test-external-display` (part of `test-hinge`) runs the
component against stand-ins for the window server and asks what a process without the
component sees; with the code of 3.3.1 it fails.

## The picture of a mirror (2026-12-23)

`display.external.frame`, and with it the window on the Mac, was black whenever no app
had a scene of its own on the display. iOS did mirror. Read from the display's pages in
backboardd while `CARenderServerRenderDisplay` returned black for the same moment
(iOS 27.2, 1080p, Settings in front):

| | `cloneMaster` of the external display | page of the external display | `CARenderServerRenderDisplay` |
|---|---|---|---|
| Duo open | `VPhone Duo Inner` | the inner display, in the middle | black |
| Duo closed | `LCD` | the cover, in the middle | black |
| an app with an external scene | none | the scene | the scene |

`Server::render_display` draws the contexts that belong to the display it is asked for.
A mirror has none: the render server copies the other display's finished frame into the
mirror's page (`VirtualDisplay::clone_update`). The first runs in October showed a picture
because Broadcasts put a scene of its own there.

backboardd therefore shares the external display's frames the way it shares the inner
display's (`FoldDisplayPages.m`; how the pages are found is in `iphone_duo_bringup.md`).
Per size it publishes a context id and the render id of its layer as the states of
`com.vphone.external-display.<1080p|4K>.context` and `….layer`. backboardd stays registered
for both names, because notifyd forgets a state with the last registration. vphoned has the
render server draw that one layer with
`CARenderServerRenderDisplayLayerWithTransformTimeOffsetAndFlags`: flag 0x10 says that the
layer is given by its render id, while `CARenderServerRenderLayer` takes a `CALayer` of the
calling process. Without a published context vphoned draws the display as before. While no
external display is connected the timers do not run and nothing is published.

`clone_update` is a plain scaled copy, which leaves two things to do:

- It does not turn the picture. The inner display is mounted upright and its interface is
  drawn turned, so its mirror lay on its side. The turn comes from
  `-[CAWindowServerDisplay orientation]` of the mirrored display, which backboardd keeps
  current for the lit display: `landscapeLeft`, `portraitUpsideDown` and `landscapeRight`
  are one, two and three quarters clockwise (`rot90`, `rot180`, `rot270` in `CADisplay`).
- It does not clear the page around the picture. Of the three pages in turn, some still
  showed an app's scene beside the mirror. Only the part with the mirror is shown, with
  black around it.

While iOS mirrors the inner display its own pages are shown, 2007x2853, instead of the
760x1080 copy. The cover is not a virtual display and its pages cannot be read, so its
mirror is the copy.

### Which apps get a scene

Apps built with an SDK before 27 get an external scene from their scene manifest. For an
app built with the 27 SDK, SpringBoard 27.2 waits for a registered
`+[UISceneAccessory externalNonInteractiveSceneAccessoryWithConfiguration:]` and mirrors
until then (`-[SBNonInteractiveDisplayWindowSceneDelegate
nonInteractiveDisplayController:companionScenesSupportedForHostScene:]`). Checked with
three builds of one test app: 27 SDK with the manifest only, mirrored; 27 SDK with the
accessory, a scene; the same app marked as built with SDK 26.0, a scene.

The build with the accessory does not get its scene on every connection. In 25 connections
made for this (iOS 27.2, 1080p and 4K) it got one 7 times, within the first half second,
and was mirrored 18 times. A mirror never turned into a scene while it was watched, 40 s
at the longest. Touching the app or connecting the display again did not settle it. The
build marked as SDK 26.0 got its scene in 4 of 4. Why is open; one lead is that
SpringBoard follows the last interacted scene
(`-[SBNonInteractiveDisplayController lastInteractedSceneProvider:didUpdateLastInteractedScene:]`).

`make -C VPhoneGuestComponents test-external-display` also draws the layers for a scene and
for mirrors in every turn, over a page with an old picture on it, at both sizes.
