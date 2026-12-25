[Patch comparison](../0_binary_patch_comparison.md)

# Motion, sensors and location

## 3D gyroscope core (2026-10-08; guest acceptance pending)

`system-backboardd-cfw-gyroscope`, declared in the Guest System set and
selected by both presets on iOS 18+, installs `/usr/lib/libvphonegyro.dylib`.
SystemHook loads it into backboardd through the same no-bootstrap daemon
route as the camera hook. It publishes a virtual HID gyro (page `0xff00`,
usage `9`); vphoned's `motion.gyroscope.set/get/clear` sends an atomic
three-axis rad/s configuration through mobile's backboardd preferences and
a Darwin notification. There is no system executable, kernel or DSC byte
change. Disabling the patch removes the added library; live environment
sync cannot reinstall an absent selected library. A provider/library update
needs a reboot, without silently restarting backboardd. The VM display app's
Features → Motion Sensors → 3D Gyroscope panel sends valid three-axis edits immediately,
with a simulation checkbox that retains values and a reset that zeros all
axes. `motion.gyroscope.set` accepts an optional Boolean `enabled` (default
true); the panel checks `motion_gyroscope_toggle` support. Writes serialize
and coalesce, preserve the latest values across old acknowledgements, and
retry pending state after reconnect. HID enumeration
and dispatch are observable separately from CoreMotion app acceptance; the
platform capability gate and optional IMU match still require guest proof.
Reveal evidence and manual acceptance: `Research/Guest/virtual_gyroscope.md`.

## Gravity accelerometer (2026-10-20; iPadOS 26.6.2 guest verified)

`system-backboardd-cfw-accelerometer` in Guest System, selected by both
presets on iOS 18+, installs `/usr/lib/libvphoneaccelerometer.dylib`.
SystemHook loads it into backboardd and SpringBoard. A built-in HID accelerometer
(page `0xff00`, usage `3`) supplies stationary gravity in g, with a monotonic
timestamp and sequence. `display.rotation` publishes the matching physical
pose through mobile preferences and a Darwin notification before its existing
orientation request. The provider keeps that pose across SpringBoard
relaunches; it streams while HID clients request a report interval and emits
one sample on enumeration/configuration changes. Raw HID alone was verified
insufficient on iPadOS 26.6.2: it enumerated but never gained a subscription,
and the language-change wedge remained. The provider also classifies its
stationary HID sample and posts it on BKOrientationManager's native queue,
replacing the missing hardware classification stage. SpringBoard recomputes
delivery and deferral after setup seeds the actual backlight state.
No kernel, DSC or system executable bytes change. Disabling the patch removes
its library; live environment synchronization never reinstalls an absent copy.
Replacing the library requires a reboot, without restarting backboardd during
environment installation. HID enumeration/dispatch alone do not establish
SpringBoard recovery; native sink delivery and interface readback are
separately observable. The isolated `gyro-regress` clone passed gravity-only
four-direction rotation, rotation lock/unlock and same-pose language-change
relaunch on `2.10.1-local.a8c22dce`, without a recovery respring/lock cycle.
Evidence and regression procedure:
`Research/Guest/springboard_orientation_stuck.md`.

**Held pose and wake (2026-11-10):** a refused `display.rotation` now keeps
the published pose, as a turned real device stays turned, and SpringBoard
takes it up once the app in front, the rotation lock or the screen allows it.
SpringBoard's half of the library also hooks
`-[SBTraitsEmbeddedDisplayPipelineManager backlightController:willAnimateBacklightToFactor:source:]`
and, when the backlight animates on, hands
`accelerometer:didChangeDeviceOrientation:` the `currentDeviceOrientation`
of a `BKSAccelerometer` of its own (SpringBoard's answered 0 after a
restart): SpringBoard stops listening while the screen is off and does not
ask on wake, and a still virtual device sends no next sample, so a turn made
with the screen off stayed unapplied. The selectors
and the `_accelerometer` ivar are resolved at runtime (present on iOS 18.6.2,
26.6.2 and 27.0.1); the factor's float or double encoding is read from the
method. Still no system executable, kernel or DSC byte change.

**Orientation kept across a SpringBoard restart (2026-12-25):** iOS 27.3.1
moved the accelerometer out of `SBTraitsEmbeddedDisplayPipelineManager` into
`SBFDevicePoseProvider`. Neither fault the two SpringBoard hooks cure is left
there, so on that generation the library installs none of them. What failed in a
27.3.1 guest was a SpringBoard restart with the device held sideways, and the
cause is in backboardd: when SpringBoard asks for orientation events,
`-[BKOrientationManager setOrientationEventsEnabled:]` posts the sample of a
CoreMotion that finds no accelerometer, Unknown (0), over the held direction.
iOS 26.6.2 has the same fault, but its manager has no such method to hook: the
calls are direct. backboardd's half of the library therefore answers in CoreMotion's
place. When `-[CMDeviceOrientationManager deviceOrientationBlocking]` returns nil or
an unknown orientation, backboardd gets the held direction; a known answer stays as
it is. backboardd announces only a direction that changed, so the library posts
`com.apple.backboardd.rawOrientation` again after its answer, for a SpringBoard that
began to listen in between.

| Process | Release has | Hooks |
| --- | --- | --- |
| backboardd | `CMDeviceOrientationManager` with `deviceOrientationBlocking`, no argument, an object result | `deviceOrientationBlocking` |
| SpringBoard | `_backlightIsOn` (`B`) and `_accelerometer` in the manager | setup and backlight callback, as before |
| SpringBoard | `_devicePoseProvider`, declared with a class that has `_accelerometer` and `accelerometer:didChangeDeviceOrientation:` | none needed |
| SpringBoard | neither | none |

Each case writes one line to the log. Every method is checked for its number
and kinds of arguments before it is replaced or called. The library's
constructor installs a second time after five seconds; without a guard that
stored each hook as its own original, and the next setup never returned. A hook
is now installed once. Restart, screen off and on, and a turn with the screen
off pass in an iPhone17,3 guest with 27.3.1.
`make -C VPhoneGuestComponents test-orientation-sink test-springboard-orientation`.

## Device attitude (2026-10-08; guest acceptance pending)

`system-apps-cfw-memory_warning` installs `libvphonememorywarning.dylib` on
iOS 18 and later. SystemHook loads it in apps outside system UI services.
The active app handles a PID-scoped request on its main queue and acknowledges
it after UIKit returns. The request creates no system memory pressure.

`system-apps-cfw-attitude` in Guest System is selected by both presets on
iOS 18+. It adds `/usr/lib/libvphoneattitude.dylib`, loaded by SystemHook
into apps, with no system executable, kernel or DSC byte change. Public
CMMotionManager methods supply a stationary pose in all four reference frames through
polling/callbacks. The same library provides independent raw accelerometer,
gyroscope and magnetometer streams. Angular velocity does not change the pose.
The same library supplies CMAltimeter with barometric pressure in kPa and
relative altitude in metres, starting at zero for each simulated subscription.
vphoned publishes the pose, sensor vectors and pressure as packed Darwin notification
states. Apps receive radians, quaternion, matrix and matching gravity.
Disabling restores the native path; removing the library and relaunching apps
reverts injection. Live sync cannot reinstall an absent selected library.
Features → Motion Sensors → Device Attitude provides live angle editing,
a simulation checkbox and zero reset. Native host subscription tests and
guest cross-compilation passed; manual guest acceptance remains.
Contract and validation: `Research/Guest/virtual_attitude.md`.

## Device attitude respring fix (2026-10-09; guest acceptance pending)

Two iOS 27.0.1 SpringBoard reports (19:41:21 and 19:42:51) show a
Core Motion thread `SIGSEGV` at `0x10`, while the main thread calls native
stop through `VPhoneAttitudeSession` during UIKit motion-effect subscription.
The app-path loader had admitted SpringBoard; a fresh simulated session also
stopped native updates without a preceding native start. SystemHook and the
attitude dylib now exclude `/System/Library/` services and SpringBoard copies;
native stop runs only for a previously forwarded native subscription.
`system-apps-cfw-attitude` keeps its identifier, selection and iOS 18+ gate;
no kernel, DSC or system executable patch is added. The new sensorless
lifecycle regression fails before the stop guard and passes after it;
sample, real host hook and injection-scope tests also pass. All 51 catalogue/
model tests in six suites passed, and the full VPhone Debug bundle built,
passed admission and strict deep signature verification. Updating the
guest environment and rebooting is required for deployment verification.

## iOS 27 locationd startup (2026-10-08)

`system-locationd-cfw-disable_auto_cohort` disables only `CLAutoCohort` in
`System/Library/FeatureFlags/Domain/CoreLocation.plist`. The guest system set
selects it for iOS 27 only; `cfw install` and environment updates back up the
original plist and restore it when deselected. Independent location silos
avoid the startup queue hangs/PAC failures seen with automatic cohorts on
the cloudOS 26.4 research kernel. No executable or PAC instruction is patched.
On `loc27-iphone` (24A435), 20 locationd restarts and 5 cold boots answered
before watchdog recovery; restoring the original flag brought back repeated
launches and a watchdog kill. A fresh iPad16,1 24A446 guest reproduced the
same PAC failure with stock cohorts; with this change, another 20 restarts
and 5 cold boots passed, with no new crash reports or watchdog actions. See
[evidence and verification](../Guest/locationd_27_0_1_startup_race.md).

## CoreLocation feature schema correction (2026-11-08)

the cohort override
now removes `CLAutoCohort.DevelopmentPhase` when setting `Enabled = false`,
including plists already written with both keys. An iPadOS 27.0.1 (24A446)
boot reported `A flag cannot have both Enabled and DevelopmentPhase keys`
for `CoreLocation.plist`. Serialized XML and binary fixtures verify the
mutually exclusive schema, retained metadata and other features, dry runs,
and idempotence. This is a configuration repair; its effect on that guest's
migration failure remains unverified. No new patch or instruction is added.

## iOS 26.4 location delivery uses an app hook (2026-09-25)

The guest's locationd accepts simulation requests but did not deliver a usable
fused fix to Maps. This change adds no Apple binary patch. SystemHook loads
`libvlocation.dylib` into app processes, where it supplies the vphoned-published
coordinate through `CLLocationManager` for authorized clients. The location
state is an atomically replaced JSON file, and removal restores the native
path. Maps showed the Tokyo and Apple Park coordinates in the running 26.4 VM;
the automatic SystemHook injection path was verified after relaunching Maps.

**Removed (2026-09-28).** The hook worked around a symptom of the former EXP
patches (issue #438), which `standard` now leaves off; see the note at the top.
SystemHook no longer loads `libvlocation.dylib`, the bundle no longer ships it,
and vphoned's `location.*` methods call IcliKit directly again. A guest that
already has `/usr/lib/libvlocation.dylib` keeps the file, but nothing loads it.

## Experimental iOS 16.6.1 desktop bring-up

Measured pairing: iPhone15,2 (iPhone 14 Pro), iOS 16.6.1/20G81 userland,
cloudOS 26.1/23B85 vphone600 boot chain. All additions below are manual opt-ins;
shipped presets and the no-plan path leave them disabled. See
`Research/Guest/ios16_bringup.md` for procedure, evidence and limitations.

- `system-launchd-exp-ios16_mach_ports` bridges the old out-of-line self-task
  Mach-port API to the newer fixed-three-port RPCs in the native launch hooks.
  `dyld-exp-ios16_mach_ports_lookup` updates the old libxpc client's pre-constructor
  lookup through a symbol-derived, bounded cache patch with undo capture.
- `system-backboard-exp-ios16_migration` skips the fresh lab's measured migration
  wait and releases its local shell sentinel/PreBoard re-block. It does not
  migrate existing user data or persist completion. `system-springboard-exp-ios16_desktop`
  avoids unavailable startup media, widget and flashlight services and uses the
  native local setup-state setter. These services remain unavailable.
- `system-systemhook-exp-ios16_surface` converts capability replies 0x28 ->
  0x18 and allocation/lookup replies 0xC68 -> 0xA68, including narrowed fields
  and the changed plane stride. Offline metadata derives the framework-private
  transport stub, verifies its instruction pattern and records its Mach-O UUID.
  The runtime detour checks UUID/expected bytes, suspends peer threads, uses
  private COW memory without writable executable pages, and restores protection.
- `system-systemhook-exp-ios16_framebuffer` translates the measured old 0x46C
  SwapEnd payload into the modern 0x560 layout. It inserts the new event/port
  slots, retaining frame token, surfaces, rectangles and measured flags. Native
  create/lock/write/read/unlock and surface lookup probes pass; submitted color
  bars and the real SpringBoard desktop are visible.
- `preboot-exp-ios16_ephemeral_storage` changes only the existing chosen/product
  ephemeral-storage fields, preserving their widths and tree size. Native
  `hw.ephemeral_storage` and `os_variant_uses_ephemeral_storage` then report 1;
  PreBoard no longer owns the shell. Restore pre-ephemeral snapshots to undo
  guest data effects; restoring device-tree bits alone is insufficient.
- `system-vphoned-exp-ios16_touchscreen` registers a built-in HID touchscreen
  only when none exists. Since 3.0, vphoned registers the same touchscreen
  on every iOS, iPadOS and visionOS guest that has none (`vp_touchscreen_start`), because
  vphone-hv gives them no touchscreen at all; the marker no longer changes
  whether it exists. With desktop startup selected, native backlight-state
  changes also publish the legacy HID factor. Real mouse swipes and clicks now
  reach the guest rather than being dropped as missing-digitizer/display-off.
- `system-springboard-exp-ios16_keybagless_ui` is restricted to a fresh ephemeral
  lab. The root daemon requires explicit markers and a strict session/persona
  keybag-directory allowlist before publishing a single-link, root-owned,
  magic-checked lease. Three signature-checked UI getters honor that lease for
  at most three seconds and otherwise forward to native. MKB/AKS and encrypted
  data remain unchanged; this is not working credentials or protected storage.
- The existing battery helper weak-imports the unavailable newer precise-power
  API and falls back to its existing ByType API. This resolves the measured
  Preferences pre-main dyld crash without synthesizing an IOKit export.

The real guest displays Home Screen, accepts mouse input and opens Settings >
General > About (16.6.1, iPhone 14 Pro, 64 GB). Initial About lookup can wait for
IOKit/SystemConfiguration quiescence; a proposed fallback was never deployed and
is excluded. Wallpaper preview fails without Metal; its cancelled, unvalidated
prototype is excluded as well. No general iOS 16/15, Metal, full audio, camera,
networking or persistent protected-data compatibility is claimed.
