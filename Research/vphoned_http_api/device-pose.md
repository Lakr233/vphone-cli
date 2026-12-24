[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Device pose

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

## `device.input_devices` (read-only)

Returns HID event-service count and whitelisted product/usage/display-geometry
properties, plus up to4096 bytes per available report descriptor as base64.
No HID event is dispatched. `available=false` reports missing native APIs or
failure to create the read client. Absent properties are omitted; their absence
does not establish a zero range. Service metadata is not a touch-hit receipt.

## iPhone pointer forwarding opt-in (local extension, 2026-10-29)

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

## Optional Duo external display (local extension, 2026-10-29)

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
