# Host Trackpad Gestures → Guest Touch

How macOS trackpad gestures are replayed as touches inside the virtual iPhone,
and the trade-offs that are load-bearing.

---

## Behavior

| Host gesture               | Guest gesture                                                        |
| -------------------------- | -------------------------------------------------------------------- |
| Two-finger scroll          | One finger presses under the pointer and follows the physical motion, then lifts |
| Two-finger pinch (magnify) | Two fingers spreading/closing horizontally around the pointer         |

Both are host-side translations of `NSEvent`s in
`VPhoneExecutable/VPhoneVirtualization/UI/VirtualMachine/VPhoneVirtualMachineView.swift`
(`scrollWheel(with:)` / `magnify(with:)`). The guest never sees a scroll or
magnify event — it sees an ordinary drag or pinch.

A swipe keeps scrolling for as long as the trackpad keeps reporting travel: it
is **not** bounded by where the pointer sits or by the size of the window (see
"Edge re-anchoring" below).

Toggle: **Device → Input → Trackpad Scroll & Pinch to Touch** (on by default). The menu
item lives in `VPhoneMenuDevice.swift` next to the other input switches and
writes through to the window's view; persisted as `trackpadGesturesEnabled`
(`UserDefaults` key `trackpadGesturesDisabled`).

---

## Injection paths

`sendTouchEvent(phase:localPoints:swipeAim:allowOutside:)` picks the channel
when the finger goes down and keeps it until the lift:

| When                                          | Channel                                                          |
| --------------------------------------------- | ---------------------------------------------------------------- |
| vphoned answers (`supportsGuestTouch`)       | vphoned `input.touch` (one finger, icli, edge flags with `touch_edge`) / `input.touch2` (two fingers, `vp_hid_touch2` in `VPhoneDaemon/Native/vphoned_touch.m`) |
| vphoned not up yet                            | the session's virtio-input touchscreen (`vphone_hv_session_send_touch`, PCI `00:05.0`) |

The virtio touchscreen is only a fallback. The guest's `AppleVirtIOInput`
(`AppleVirtIO.kext`, matching `IOVirtIOPrimaryMatch` `0x00121af4`) publishes
`AppleVirtIOInputKeyboard`, `AppleVirtIOInputMouse` and
`AppleVirtIOInputTrackpad` and nothing for a direct-touch device: the guest
lists `vphone VirtIO Touch` as Generic Desktop page 1, usage 2, a mouse, and
takes no tap from it. The driver accepts only the key codes `0x110` to `0x112`,
the mouse buttons (read in the macOS 27.3 kernel), and vphone-hv sends
`BTN_TOUCH` (`0x14a`). So a click there moves the pointer and presses nothing: on
visionOS 27.2.1 the icon under it highlighted and did not open.

vphoned's injection needs a touchscreen as well. backboardd routes injected
digitizer events through the main touchscreen service (Digitizer page 13,
usage 4) and drops them when there is none, and a vphone-hv guest has none
(`device.input_devices` lists the gyroscope, accelerometer, consumer and
telephony services and the virtio mouse, nothing on page 13). So vphoned
registers a placeholder HID touchscreen at startup on iOS, iPadOS, visionOS and
HomeView when none exists (`vp_touchscreen_start`,
`VPhoneDaemon/Native/vphoned_touchscreen.m`), the same device the iOS 16.6 lab
registers; it sends no reports of its own. `GuestRuntimePlatform.registersTouchscreen`
holds the choice per family.

2.x on Virtualization.framework had a USB touchscreen for 26.x and later. When
3.0 left vphone-hv as the only VM process, clicks stopped reaching iPhone and
iPad guests on every path (#1097): the virtio device is a mouse, and injected
touches had no touchscreen to go through. Vision Pro guests had the same gap up
to 3.3.1, and their vphoned did not advertise `touch` either, so the window sent
clicks to the virtio device. With the touchscreen, clicks in the VM window open
apps and list rows on visionOS 27.2.1. Scrolling, dragging and pinching were not
tested there.

The 2.x device, from its report descriptor (`iphone_duo_inner_hid_service_20261026.json`
in `Evidence/`), was a USB HID touchscreen named "Virtual USB Touch Screen"
(vendor `0x05ac`, product `0x8108`, page 13 usage 4, display integrated) with
four fingers per report. Each finger had an index, in range, touch, and absolute
X and Y from 0 to 32767 over the whole panel. It had no field for rotation, scale
or screen edges, and every guest family got it.

A HomeView guest runs the tvOS agent, where icli refuses every point input, so
its one-finger `input.touch` with normalized coordinates takes vphoned's own
injection (`vp_hid_touch_edge` without an edge). `input.tap`, `input.swipe` and
`input.touch_sequence` stay refused there. In 2.x its USB touchscreen was driven
by the dext `com.apple.AppleUserHIDDrivers`, for which its preset sets
`supports-driverkit` (`devicetree-cfw-homeview_touch`). On iOS the same dext
takes an `IOHIDUserDevice` (`hardware_keyboard.md`); on HomeView this is from
reading and still needs a guest.

Under vphone-hv, Apple Watch guests still have no touchscreen. vphoned advertises
`touch` there as well, so the window sends it their clicks, but nothing in the
guest routes them. This is from reading the code; it was not checked on a guest.
Apple TV and HomePod guests are driven by buttons.

A guest that predates `touch2` advertises no `touch2` capability
(`VPhoneGuestControl.supportsMultiTouch`), so pinch degrades to a single-finger
move there; the auto-update push normally brings the new agent in.

**Why the guest has its own injection path at all.** icli — the guest's general
automation package — carries exactly one digitizer point per event
(`TouchEvent{phase, x, y, delayMS}` → `icli_hid_touch(phase, x, y)`), so a pinch
cannot be expressed through it. `VPhoneDaemon` therefore builds two-finger hand
events itself over the same private digitizer API. Finger 0 keeps
`index = 1, identity = 2` so the icli-driven single-finger path is unchanged; the
second finger carries its own identity so the guest tracks it separately.

`allowOutside` forwards coordinates past the view instead of clamping them.
Keep it: the finger model runs past the edge on purpose during a re-anchor, and
clamping the reported position would make the release snap back to the edge.

---

## Direction convention

`scrollingDeltaX/Y` carry AppKit's scroll direction, which is inverted by the
user's natural-scrolling preference. The code compensates with
`event.isDirectionInvertedFromDevice` and treats the result as the physical
finger direction, with one extra sign on the x axis:

```swift
var dx = -event.scrollingDeltaX
var dy = event.scrollingDeltaY
if event.isDirectionInvertedFromDevice { dx = -dx; dy = -dy }
// dy > 0 == finger moved up, dx > 0 == finger moved right
```

The vertical sign comes from the header contract (`NSEvent.h`: "the event's
scrolling values are inverted from the device's physical direction …
compensate by multiplying -1") plus the historical NSScrollView convention
that the un-inverted delta is positive for an upward gesture.

The horizontal sign is **empirically calibrated**, not derived: with both axes
compensated the same way, hardware testing showed the guest finger following
the fingers vertically but mirrored horizontally. The two axes apparently do
not share a baseline. `scrollDelta(of:)` is the single place this lives — flip
the sign there if a base or a scroll-preference setting comes out reversed.

Guest coordinates are top-left origin, so "up" means a smaller `y`; the view's
non-flipped local space is converted by `normalizeCoordinate`.

---

## Gesture state machine

1. **Start threshold.** A finger is only pressed once the gesture has travelled
   `scrollStartThreshold` (2pt), and the carried travel is applied immediately
   afterwards. Taps and zero-travel scrolls therefore never reach the guest as
   a click, and the finger never sits idle after being pressed — which is what
   turned pointer rests into long presses and text selection.
2. **Throttled updates.** Trackpads emit 60-120Hz. The finger's position
   advances on every frame, but events are forwarded at most once per
   `scrollMinSendInterval` (1/70s); the release carries the final position. At
   120Hz that halves the traffic into the guest's HID queue, which was showing
   up as stutter and as the finger drifting on after the gesture ended.
3. **Edge re-anchoring.** See below.
4. **Home strip snap.** An upward swipe that starts inside the bottom
   `homeEdgeSnapFraction` (10%) of the window is pressed at the very bottom edge
   instead of at the pointer. See below.
5. **Pinch exclusion.** A drag and a pinch never overlap: `magnify` is ignored
   while a synthetic finger is down and vice versa, because interleaved
   one-finger and two-finger touches leave the guest with no coherent gesture.
   `mouseDown` also releases any synthetic finger so it cannot steal the slot
   from a real click.

---

## Starting point and the Home indicator strip

The finger normally presses down wherever the pointer is, which lets the pointer
position pick the gesture: from the edge it is an edge gesture, in the content
area it is a scroll.

Unlocking is the one case where that is not enough. iOS only recognises an
upward unlock / home gesture when the touch **begins** inside the Home indicator
strip at the very bottom of the screen. A swipe starting a few points higher is
an ordinary drag, so on hardware the lock screen unlocked with the pointer
parked on the bar and stopped working as soon as it moved up a little — the
boundary, not the travel budget, was what changed.

`scrollStartPoint(for:travel:)` covers that: an upward swipe (`travel.y > |travel.x|`)
starting inside the bottom `homeEdgeSnapFraction` of the window is pressed at
`y = 0` instead. Everywhere else the pointer is used verbatim, so the rest of
the window keeps scrolling normally — including the bottom area for downward
swipes.

Cost: an upward swipe that begins in that bottom strip is a home / unlock
gesture rather than a scroll, which is the same trade the real device makes. If
that strip feels too tall (or too short) for unlocking, tune
`homeEdgeSnapFraction`.

---

## Edge re-anchoring (why the swipe is not limited by the pointer)

iOS scrolls a view by moving the touch: the offset equals the distance the
finger travels **on screen**. A window is finite, so a finger that simply walks
in one direction runs out of screen — and once past the edge the guest clamps
the touch to the border and stops following it, which makes the rest of the
swipe scroll nothing at all. That is what "the swipe stops early, and how early
depends on where my pointer was" was: the travel available was the distance
from the pointer to the edge in the direction of the swipe.

Handing out-of-range coordinates to the guest (`allowOutside`) does not fix
this on its own — the clamp happens inside the guest. It only keeps the host's
own model honest about where the finger is.

The fix is to give the swipe a fresh window of travel whenever it runs out:

```swift
if isPastScrollEdge(target) {
    scrollOverflow.x += delta.x
    scrollOverflow.y += delta.y
    if hypot(scrollOverflow.x, scrollOverflow.y) >= Self.scrollRebaseThreshold {
        rebaseScrollTouch()          // lift here, re-press on the far side
    }
}
```

`rebaseScrollTouch()` lifts the finger at the edge and presses it back down at
`scrollRebaseLandingInset` (12% of the window) measured from the edge it ran
into, **towards the opposite side**. Every re-anchor therefore hands back
roughly a full window of travel in the direction of the swipe, independent of
where the pointer is — that is what removes the pointer-position dependency.

Two details are load-bearing:

- **The gap.** `scrollRebaseGap` (20ms) separates the lift from the re-press,
  and the re-press is issued on the next scroll event once the gap has elapsed.
  Back-to-back events that share a timestamp get folded into a single move by
  the guest, so the touch appears to teleport from one edge to the other: iOS
  reads that as one very fast drag in the wrong direction and the content snaps
  back across the whole window.
- **Travel banked during the gap is replayed** (`flushScrollPending()`), not
  dropped, otherwise a fast swipe would lose distance to every re-press and the
  scroll would lag behind the fingers.

The threshold (12pt) is deliberately small: past the edge the finger is clamped
by the guest, so every frame spent out there is a frame where the guest sees an
idle finger — which it escalates into a long press if it goes on long enough.

### Rejected: momentum replay

Following AppKit's inertia stream dragged the guest on after the user had
stopped ("my hand is off the trackpad and it is still scrolling"). Momentum is
AppKit's synthetic deceleration; the guest produces its own once the finger
lifts at `.ended`, so replaying it double-counts. `momentumPhase` events are
now dropped — they only force a release in case a finger is somehow still down.

---

## Remaining simplifications

- **One swipe still costs a re-anchor every ~88% of the window.** Each one is a
  20ms lift. That is the price of unbounded travel; the alternative is a swipe
  that stops at the window edge.
- **Pinch radius is clamped** to `[8, min(width,height) * 0.45]` and only
  changes with `magnification`; the pinch center stays where the gesture began.
  Near a screen edge the two fingers get clamped independently, which distorts
  the ratio slightly.
- **Mouse wheels are untouched** — only events with
  `hasPreciseScrollingDeltas` are translated. Devices that report deltas without
  gesture phases (e.g. Magic Mouse) get a full press-drag-release per event so
  no finger is left pressed.
- **`scrollToTouchScale`** is 1.5, not 1: a single trackpad swipe produces much
  less travel than a finger covers on a phone screen, so at 1:1 an ordinary
  swipe could not carry a gesture that has to cross a third of the screen
  (unlock, back) to completion. It is the knob for "how much scroll per
  centimetre" — raise it for longer travel per swipe, lower it to make the
  finger easier to aim.

---

## Manual verification checklist

Requires a VM with the paired base and a physical trackpad.

1. Home screen: two-finger swipe left/right — pages turn in the same direction
   as the fingers.
2. Lock screen: an upward swipe unlocks with the pointer parked on the Home bar
   **and** with it anywhere in the bottom 10% of the window.
3. Settings (long list): a single long swipe scrolls the whole list from top to
   bottom without stopping part-way, **from any pointer position** — including
   with the pointer parked against the edge you are swiping towards.
4. An upward swipe starting *outside* the bottom strip must still scroll, not
   unlock.
5. Swipe distance and speed track the fingers: no lag, no run-on after release.
6. Photos/Maps: pinch out zooms in, pinch in zooms out.
7. Resting the pointer over text and swiping must not start a text selection.
8. Toggle the menu item off — trackpad gestures stop, mouse drag still works.

## Explicit mouse capture (local extension, 2026-10-29)

Pointer capability advertising and host capture are independent. The local
`iPhonePointerEnabled` preference makes iPhone guests advertise the same
transport as iPads, without promising guest-side pointer handling. Each VM
window starts with `isMouseCaptured = false`. Normal clicks never enable it.
Device → Input → Capture Mouse explicitly captures; Release Mouse there or
Control–Option–M releases. A local key-event monitor reserves the release
shortcut before VZ keyboard forwarding. Focus loss and window close also
release capture.

Capture disassociates hardware movement from the Mac cursor and accumulates
relative event deltas in view coordinates, clamped to the view bounds. The
existing interface-point conversion supplies normalized guest coordinates.
Click, drag, release and native scrolling all use the same accumulated point.
Release sends buttons=0 if any were held, ends native scrolling, re-associates
the Mac cursor and restores the arrow. The opt-in preference persists, but
actual capture is deliberately never persisted. Existing trackpad-to-touch
behavior applies outside capture.

### Mouse over the display (2026-11-13)

From 2.15.1 to 2.16.1 the capture above was the only way the guest's pointer
followed the mouse: `guestPointerFollowsMouse` required `isMouseCaptured`, so
an iPad showed no pointer unless Capture Mouse was on. Before that an iPad's
pointer followed the mouse whenever the trackpad switch was on (`fa0eb503`).

Device → Input → Mouse Over Display chooses what the mouse is over an iPad's display
when it is not captured:

- **Guest Pointer** (default): the iPad's pointer follows the mouse's absolute
  position and the Mac's cursor is hidden over the display, as before
  2.15.1. Leaving the display brings the Mac's cursor back.
- **Touch**: the mouse is a finger; a click is a tap and no pointer shows.

The choice is saved per Mac user in `com.vphone.bundle`'s defaults
(`guestMouseMode`, `pointer` or `touch`) and applies to every window. An
iPhone that only advertises pointer input (`iPhonePointerEnabled`) is not
followed outside capture: iOS may draw no pointer there, and the Mac's cursor
would be hidden with nothing in its place. Capture Mouse is unchanged and
still never saved.

Capture changes made with it:

- The window subtitle says the mouse is captured and names Control–Option–M
  for as long as it is.
- A guest disconnect releases the capture. Before, a capture that lost the
  guest left the Mac's cursor hidden and held in the window.
- One `mouseMoved` can reach the view twice, through its tracking area and as
  the window's first responder. Absolute positioning hides that; capture adds
  each event's delta, so the pointer moved faster than the Mac's cursor. A move
  with the timestamp of the last one counted is skipped. On an iPad16,1 guest
  the user saw capture move faster than the Mac's cursor before this and at the
  same speed after it; nothing else about capture changed between the builds.

Hardware keyboard attachment remains a boot configuration: `config.keyboards`
is either `[VZUSBKeyboardConfiguration()]` or empty. The SDK's runtime USB
controller API takes `VZUSBDevice`; its keyboard configuration is not that
protocol. This does not rule out future research on private runtime keyboard
attachment; no such experiment was performed here.

Deployment: Release VPhone build passed; installed host bundle
`2.14.0-local.54db0340` and restarted iPhone-Duo (guest connected in four
seconds). Guest resources remain at `2.14.0-local.cc9b04bc`, which contains
the identical guest opt-in code; the final capture change is host-only.
The boolean opt-in was read back true after restart, and an unpressed
`input.pointer` request had previously succeeded. The native UI-control tool
encountered stale-bundle checks and then timed out opening the updated menu;
manual capture/release verification was requested from the user. Do not treat
build success or pointer RPC success as proof of the release shortcut.

The user then tested Device → Capture Mouse and Control–Option–M and
confirmed “Capture and release work.” The final build remains installed;
capture defaults off and the persistent iPhone capability opt-in remains on.
