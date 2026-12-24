[iPhone Duo bring-up](../iphone_duo_bringup.md)

# 2026-10-28 morning: fold-closed orientation regression (user-reported)

User report after the overnight session: the fold toggle "only switches
landscape/portrait, no inner/outer switch", with a screenshot of the home
grid rotated 90°, vertical dock, right-edge clipping. Reproduced on
`2.12.1-local.5ffed6ae` with one RPC: `display.posture {"position":"closed"}`
lands bounds 466×678 (cover mode applied) but interface orientation 3 with a
2853×2007 landscape framebuffer.

False leads worth recording: the folddisplay log appears to "stop" at a
timestamp because `files.read` returns the FIRST ~512 KB of a multi-MB file —
always check `files.list` mtimes before concluding a dylib died; the map
JSON's fields can also be stale across a VM restart (the file persists), so
`display.orientation` (asks SpringBoard live, IcliKit) is the truth for
interface degrees, not the map's `interfaceOrientation`.

Root cause chain (each link verified on the live guest):

1. **Stale-table resolve.** `setDevicePose` resolved portrait against the map
   JSON immediately after the viewport landed. The JSON's `configurationBounds`
   updates at the apply, but the scene's mounting table follows on the next
   export, so the first read still carried the previous panel's table: closing
   resolved portrait to device 3 (inner's rotated portrait) which the
   identity-mounted cover renders as landscape.
2. **Cover arbiter latch.** The cover scene's traits arbiter derives its
   direction once, at the mode swap, from the pipeline's cached device
   orientation, and after that no input channel reopens it — pose override
   (device 1), `pose.refresh` (pipeline re-read), forced arbitration, the
   accelerometer sink (delivering device 1), and the public `display.rotation`
   path all verified portrait-side while the pipeline stayed landscape.
   `vpMainInnerWindowScene()` returning nil in cover viewport also made the
   dylib's refresh/arbitration/actuation handlers refuse outright
   ("refused outside Main inner"), so the inner panel's self-healing
   (`native callback direction=1`) had no cover equivalent.
3. **Boot restore hardcoded device 1** as the pose value (the pose enum's
   portrait, not the mounted device value), so a folded boot could restore a
   landscape interface depending on which table the export carried at ladder
   time.

Fixes (vphoned + dylib, all in this session's builds):

- `GuestAPI+Device.swift` `setDevicePose`: self-verifying resolve loop —
  request a fresh map export, resolve portrait, set pose + accelerometer,
  poke `pose.refresh`/`arbitration.refresh`/`actuation.refresh`, confirm via
  `interfaceRotationDegrees() == 0`, re-resolve once with the settled table;
  accelerometer seeded to 0° and `pose.refresh` posted BEFORE the viewport
  apply when closing; closing while unlocked+lit now sleeps the display
  (real hardware blanks the inner panel; the cover lock screen is the native
  cover presentation — verified portrait at every folded boot).
- `GuestFoldPose.swift`: boot ladder resolves the portrait device value from
  the live map instead of hardcoding 1, stops only when SpringBoard answers
  portrait, and pokes `pose.refresh` before the respring-replay viewport
  apply.
- `libvphonefolddisplay.m`: new `vpOrientationArbitrationScene()` (inner
  scene, else the active Main-identity scene while the persistent viewport is
  live) used by the refresh/arbitration/actuation handlers; the actuation
  handler, when the arbitration scene is the cover, completes the native
  callback chain with the cover's native portrait direction instead of the
  latched pipeline value — this is the link that actually breaks the latch.

Verification on `2.12.1-local.f16a7b5f` (duotest-m5): boot-closed portrait;
3× open↔closed roundtrips all landing 669×951/0° and 466×678/0° with a
portrait framebuffer in both states; cover wake lock screen portrait; inner
rotation matrix 90/0/270/0 exact; open home screen visually clean (portrait
grid, horizontal dock, no clipping). Known remaining behavior: closing while
unlocked sleeps the screen by design — the next wake presents the cover lock
screen (clock) and `screen.unlock` (or a swipe) returns to the home layout.

Follow-up (same morning, animated sweeps): the fold panel's animated sweeps
(duration > 0) exposed two residual transients. The hinge sweep's
fully-closed band crossing re-derives the cover direction once more near its
end, after vphoned's first correction; and opening carried the cover's
portrait pose (device 1) into the rotated inner mounting, flashing
landscape-left until the loop re-resolved. Fixes: the resolve loop's first
pass now pokes pose-refresh/arbitration/actuation immediately after the
bounds confirm (the export wait moved to the retry pass only), the posture
path holds one final actuation batch until `vp_hinge_get()["sweeping"]`
clears, the open direction seeds the measured inner portrait (device 3 /
270°) before the viewport apply, and the dylib's viewport adoption completes
the cover actuation inline (`vpScheduleViewportAdoption`), so the correct
direction lands in the same adoption turn instead of a second later. Button
path (duration 0) verified 3/3 roundtrips clean; animated paths sample clean
with an occasional single-sample (~0.2 s) self-healing blip on close.

Follow-up (landscape re-flow): rotating the open panel to landscape left
the home grid in its portrait arrangement rendered sideways with a black
side band — the Main mode keeps portrait dimensions on this platform, so
the rotation pipeline turned the framebuffer but nothing re-delivered the
scene's coordinate space (no icon-family switch, no resize propagation;
those only ran from the fold adoption chain). Two fixes: the dylib's
orientation actuation now also submits the public
`requestGeometryUpdateWithPreferences:` for the actuated direction, so
UIKit swaps the scene space to 951x669 and the grid/dock/status re-flow
(verified visually at 90 and 270); and the host window's orientation poll
only re-applied the window turn when the panel size changed, so a rotation
on the same panel left the window in the old aspect — it now follows the
orientation change itself (animated turn, fold panel changes stay forced).

Follow-up (rotation memory across folds): an explicit landscape now
survives a fold cycle. `display.posture` records the interface degrees at
close (90/270 only) in a session-scoped memory, presents the cover
portrait as before, and on opening replays the remembered direction
through the same seed/resolve-and-confirm path — the open-side seed now
resolves the desired interface against the measured inner table instead
of hardcoding device 3, and the sweep-hold check and rotation fallback
follow the target degrees. Verified: 90° and 270° both restore after a
closed→open cycle with correct landscape re-flow; a portrait fold cycle
stays portrait. The memory is session state: a reboot restores portrait
through the boot ladder.

Follow-up (state machine rework): the orientation model now matches the
hardware. The cover has no rotation state — it always presents portrait
(466×678), and the fold closes onto a LIT cover screen (the earlier
sleep-on-close made the fold button look like "screen off" and is
removed; the cover arbiter override keeps portrait upright there for both
the unlocked layout and the lock screen). The inner panel rests
LANDSCAPE: its rotated mounting maps the natural device pose (accel 0°)
to interface landscape-left (90°), so an unfold — and a folded boot —
presents the inner default directly, and portrait on the inner panel
stays an explicit rotation. The session-scoped fold rotation memory from
the previous entry is removed (the default owns the post-unfold state);
the boot ladder resolves the desired interface per target viewport
(cover "0", inner "90") and stops only when SpringBoard answers the
target degrees. Verified: folded boot and every unfold land 90° with a
correct landscape re-flow; every close lands a lit portrait cover;
explicit rotations 0/90/270 still settle; 3× cycles green.

Follow-up (cover presentation band): the folded black band under the cover
content traced to the host window, not the guest. The guest anchors the
466x678 cover mode at the framebuffer's top-left and the window's layout
crops exactly that region (1398x2034) full-bleed at the panel's scale —
verified by pixel-brightness profiles of the raw framebuffer (content in
rows 0–~2050, pure black only below the mode). The visible thick band was
the inner-aspect window still showing the whole framebuffer for up to the
orientation poll's one-second period after the fold: the cover content in
the top 71 percent, black below. The fold action now runs the poll as soon
as the posture RPC returns, so the window takes the cover crop immediately.
(A guest-side experiment that centered the scene frames moved nothing —
scene windows ignore the settings-frame origin — and was reverted; the
top-left anchor is the load-bearing contract between the two sides.)

Follow-up (wallpaper on the landscape-rest inner panel): two symptoms
after the state-machine rework — the wallpaper missing at a boot that
rests landscape, and a ±90°-misrotated wallpaper after rotations. Both
traced to the wallpaper orientation pulse
(`presentation.wallpaper.pulse` → `vpPulseNativeWallpaperOrientation`),
a portrait-era lease that re-aimed the wallpaper controller and force-set
its view frames; with the coordinate-space machinery now delivering the
rotated scene geometry natively, the lease fought it (interface-code
rotation applied on a rotated mount = a net 90° error, direction
following the rotation side). vphoned no longer posts the pulse from the
rotation or posture paths; the native wallpaper rotation owns the
follow. Verified: boot-rest-90 wallpaper present and upright, rotations
0/90/270/90 all correct, cover lock wallpaper intact, close→open cycle
upright landscape. The dylib handler remains registered but idle.

Follow-up (wallpaper direction, corrected): the wallpaper controller takes
the device-side orientation code, whose landscape names mirror the UI ones
(UI landscape-left 4 presents upright as 3; portrait stays 1) — passing the
raw interface code quarter-turned the image on every landscape. The pulse
posts removed earlier are restored and the pulse maps its target through
that mirror before re-aiming the controller and sizing the views. Verified
by brightest-pole measurements of the wallpaper across boot-rest 90,
portrait, 90, and close→open cycles (pole at the top in each). Known
remaining edge: an explicit 270 rotation leaves the wallpaper view
portrait-sized at the landscape interface (content upright-ish but
letterboxed) — the 270-side native layout races the pulse's frame pass;
chase separately if 270 matters on the hardware.

Follow-up (QuickAction glyph sizes): the uniform 0.68 transform left the
flashlight towering over the camera — the glyph frames are symbol metrics
times one shared multiplier, so tall symbols (flashlight.off.fill,
20x37pt) render twice the camera's height (camera.fill, 24x18pt) under
any uniform factor. The walk now normalizes each glyph's LONG side to
16pt (the accepted camera size: 23.57 x 0.68), computed per instance
from its live frame and clamped to 0.2...1.0: the flashlight lands at
~0.44, the camera keeps ~0.68, and any future glyph — including the
lock-screen focus button (same CSQuickActionImageGlyphView class,
created only while a Focus is active) — normalizes without a per-action
table. Verified on the cover lock screen (both glyphs now matching
extent, flashlight slim); the Control Center focus module icon measures
consistent with its neighbours and is a different (CCUI) family.

Follow-up (deployment staleness + fresh rebuild): two infrastructure
findings from the wallpaper chase. First, the offline guest-environment
update (set-bundle --update-environment / cfw update-environment) served
the PREVIOUS build's dylib — proven by a build marker absent from the
guest while the bundle contained it; two page-rounded builds sharing a
byte size hid the skip from casual checks. A size-changing padding
buffer now keeps the folddisplay dylib's size per-build distinct, and
the fold-family dylibs (folddisplay, foldguard, hinge, posterprobe) were
added to vphoned's `environmentLibraries` allowlist so the running
machine's hash-based environment sync can update them too. Second, the
first environment rewrite that actually changed sizes was followed by a
boot kernel panic (AppleSEPManager backtrace, pid 0, three consecutive
boots) — unreproduced elsewhere and not yet root-caused; the machine
was deleted and recreated (vm create --device iPhone19,4 --no-template,
standard preset, every step passed). The fresh restore delivers the
current dylib directly (marker verified in-guest), the wallpaper
orientation bridge installs, and 3× fold cycles land closed 466×678/0°
and open 669×951/90°. Wallpaper orientation judgment needs the user's
directional wallpaper set again on the fresh machine.

Follow-up (wallpaper flakiness, honest status): on the fresh machine the
landscape wallpaper is path-dependent — sometimes a correct full-bleed
frame, sometimes a portrait-width strip with a gray-black remainder,
with the display stream even observed frozen across three rapid
rotations (byte-identical captures). The pulse (frame sizing) +
orientation bridge (device→interface through the mounting table) +
device-code mirror are all armed together now; each individually helps
one path but no combination is stable across sequences. Remaining
suspicion: photo wallpapers render through the poster-extension
processes (PhotosPosterProv and siblings), whose hosted-scene rotation
our SpringBoard-side hooks never touch — the next engineering round is
injecting an orientation follower into those extensions (SystemHook
already routes PosterBoard* processes for the probe). A quick layer
bisect anyone can run: set a built-in STILL wallpaper (Settings ›
Wallpaper) and rotate — if stills stay upright in every direction, the
bug is confined to the extension-rendered photo path.

Follow-up (QuickAction repeat application, 2026-10-28): the long-side walk
was using each glyph's `frame`, which can include the transform already
applied by an earlier rotation or fold pulse. Repeated passes therefore were
not idempotent and could shrink the camera. The walk now reads the
untransformed `bounds`, keeps the flashlight's 16pt long-side target, and
restores the camera to a 0.82 factor; repeated pulses converge to the same
transform. Each glyph now also retains its first native bounds in an
associated value, so a later private layout rewrite cannot feed a transformed
size back into the next pass.
Orientation actuation also schedules three coalesced main-queue passes after
the native CoverSheet layout returns, so a glyph rebuilt late in the rotation
cannot remain at the unscaled native transform.

Follow-up (wallpaper editor loading and floating scene position, 2026-10-28):
the poster probe was issuing a new geometry request every 1.5 seconds while
the PosterBoard editor kept its portrait scene contract. That reset the Add
New Wallpaper loading transition indefinitely. The probe now coalesces
requests, leaves PosterBoard itself alone, and only follows hosted poster
renderer processes. The settled orientation is read from the daemon's Darwin
notification state before falling back to the map file. SpringBoard also keeps
the portrait floating editor scene at its native size and centers it inside
the landscape poster host; renderer containers still fill the native presenter
bounds.

Follow-up (rotation wedge on the recreated machine, 2026-10-28 PM): after
the first 270° request on the recreated duotest-m5, every rotation away
from the inner rest (90°) is refused — the RPC times out with "The Duo
scene did not settle", the pose override verifiably holds the requested
device value during the window (portrait request: pose 3), the
accelerometer sink is healthy, and the forced arbitration still concludes
interface 4 (the mount's mapping of the REST pose device 1, not the
requested device 3). The scene geometry request now fails with
UISceneErrorDomain 101 ("windowing mode does not allow programmatic
changes to interface orientation") — the same public call that delivered
the landscape re-flow on the original machine. Bisection so far: not the
experiment flags (none on disk), not the rotation lock (all keys false,
full lock-cycle does not clear it), not the merged dylib (reverting
libvphonefolddisplay to the pre-merge commit changes nothing), not the
hinge preferences (clean 180°), and not a stale vphoned (pose.refresh now
rides setRotation's sequence too, commit e409fa2b build). The wedge
survives reboots and code reverts, and 0↔90 DID work in the machine's
first minutes before the first 270 request wedged it — pointing at a
persistent guest state or a machine-creation difference (the recreate ran
the current template flow: setUpTemplate/trimTemplate steps the original
never had). Next round: (a) recreate a second machine with trimming
disabled and diff the arbitration behavior, (b) instrument the traits
arbiter's supported-orientation query, (c) compare the scene's
effectiveGeometry on the two machines.

Follow-up (rotation wedge root-caused to the creation firmware chain): the
recreated machines' rotation refusal is not code. A clean bisection on a
virgin control machine (duotest-m6, created with vm create --no-template,
current preset): rotations away from the constructed orientation are
refused under (a) the current build, (b) the pre-broadcast vphoned with the
c868 dylib, and (c) the current vphoned with the bridge-free 80800232
dylib — the exact dylib under which the original machine's rotation matrix
was green this morning. Every display-side suspect is cleared; the one
remaining variable is the boot chain: the original duotest-m5 was created
on an older bundle's firmware (its bootChainBundle read 2.12.0), while
both recreates were created with today's build as their chain, so a
regression inside the current standard preset's firmware patches
(kernelcache or dyld-shared-cache guest patches) breaks orientation
arbitration on machines restored with it. Separately, a refused rotation
also poisons the persisted hinge preference to angle 0 (folded) — the
next boot then emulates a folded phone (dark inner screen, home does not
wake); `display.posture open` revives it. Next round: create test
machines with subsets of the standard preset (--block/--allow) to find
the offending firmware patch; also make the rotation path clamp the
persisted hinge to a sane state on refusal.

Follow-up (corrected framing, per product knowledge): real iPhones never
rotate SpringBoard — home-screen rotation is an iPad behavior, and on the
Duo it is a foldable capability. The recreated machines refusing
`display.rotation` are therefore showing STOCK iPhone semantics, not a
broken arbiter; the original machine rotated because the dylib's
orientation-actuation replay FORCED the pipeline, and its scene ACCEPTED
programmatic orientation changes — the recreated machines' scenes refuse
with UISceneErrorDomain 101 ("windowing mode does not allow programmatic
changes to interface orientation"). The regression is thus narrowed to
one question: what made the original's SB-main scene permissive to
programmatic orientation while every machine created on the current
chain refuses. Targeted eliminations on virgin machines: blocking
system-springboard-cfw-fold_display (identity padding) does not restore
rotation (duotest-m7); artwork-device-subtype 2556 predates both eras;
the product-id patch is off in presets; scene-status policy is automatic
on iPhone19,4; the ebed07c3 DSC hunks are structural. Remaining probe
for the next session: instrument the SB-main scene's windowing-mode and
activation-condition state at construction (the 101 check's input), and
disassemble SB's programmatic-orientation gate to name the exact
capability it consults — then either supply that capability for foldable
guests or route the rotation path through the API that gate permits.
Also recorded: a refused rotation persists a folded (angle-0) hinge
preference — the next boot sleeps the inner screen; `display.posture
open` revives it; the rotation path should clamp the persisted hinge on
refusal. duotest-m6 and duotest-m7 exist for testing (m7 with
fold_display blocked at creation).

Follow-up (rotation refusal: definitive isolation): display.rotation works
perfectly on the iPad guest (duotest ipad-mini-01: 90° and 0° both settle
exactly) — the vphoned rotation mechanism, the accelerometer, the pose
override, and the actuation pipeline are all correct. The refusal is
specific to the iPhone19,4 platform identity in the VM: on every fresh
iPhone19,4 machine, SpringBoard constructs its scene with a windowing
mode that returns UISceneErrorDomain 101 for programmatic orientation
changes, regardless of (a) fold_display/fold_guard/hinge patches blocked
or present at creation, (b) the foldable_vm_subtype identity blocked,
(c) the folddisplay dylib physically deleted from /usr/lib with SB
resprung — the refusal persists in all cases. The original machine's
rotation ability came from state accumulated over days of bring-up
(specific source unidentified; candidates include launchd environment
variables, MobileGestalt caches, or preference-domain keys that our
early sessions set and that a fresh machine lacks). This is consistent
with product behavior: stock iPhones do not rotate SpringBoard; the
capability is iPad-native and fold-hardware-gated on the Duo. Next
session should either identify the specific state that unlocked it on
the original machine (diff com.apple.springboard and backboardd
preference domains between a working and a refusing machine — needs a
working reference), or implement the rotation path through a channel
that does not consult the windowing-mode gate (the layout-class override
swizzle, or a SpringBoard-private rotation API).
