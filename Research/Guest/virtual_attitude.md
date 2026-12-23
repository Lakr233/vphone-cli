# Device attitude simulation

## Contract and panel

vphoned capability `motion_attitude` exposes `motion.attitude.get`,
`motion.attitude.set {roll,pitch,yaw,enabled?}` and `motion.attitude.clear`.
Set requires finite JSON numbers: roll/yaw in [-180,180] degrees, pitch in
[-90,90]. Booleans, strings, missing/non-finite/out-of-range angles are rejected.
`enabled` must be a Boolean and defaults to true. Clear disables and zeros;
set with enabled=false retains angles.

**Features → Motion Sensors → Device Attitude…** (Chinese:
**功能 → 运动传感器 → 设备姿态…**) offers immediate edits, a simulation checkbox
and zero reset preserving the checkbox. The gyro panel is in the same submenu.
Both share the serialized/coalesced writer and retry/reconnect model.
UI/RPC use degrees; Core Motion uses radians. Zero is face-up, gravity (0,0,-1)
g. Pitch is about X, roll about Y, yaw about Z: R = Rz(yaw) Rx(pitch) Ry(roll).
The quaternion represents R. Core Motion's rotation matrix maps reference
vectors into device coordinates using the transpose of R. Its negative third
column gives gravity in g.
Pitch ±90° makes Euler roll/yaw singular; quaternion/matrix remain well-defined.

The pose stays fixed until the editor changes it. Gyroscope updates supply
rotationRate independently and never integrate into the pose. Heading remains
invalid (-1). No UIKit/display orientation changes are sent.

## Injection and transport

Guest System declares `system-apps-cfw-attitude`, selected by both presets on
iOS 18+. It adds `/usr/lib/libvphoneattitude.dylib`. SystemHook loads it into
apps before the optional tweak loader; no bootstrap or new daemon is required.
The attitude loader excludes `/System/Library/` processes and SpringBoard
copies, even though their executable paths can contain `.app/`. The dylib
enforces the same exclusion before registering notifications or replacing
methods, so an older SystemHook cannot activate the hook in those services
after a live library update.
Safe-mode/injection-disable flags still apply. No system executable, kernel or
DSC bytes change. This intercepts the app's public Core Motion boundary;
it does not claim that raw gyro HID events are fused attitude samples.

All four CMMotionManager device-motion start methods, stop, interval, polling,
availability, active state and reference-frame getters are covered. All four
frames (arbitrary, arbitrary corrected, magnetic north, true north) are
simulated and advertised with the same pose. Yaw counts from the frame's X
axis, which points north in the two north frames. Magnetic and true north
coincide because the simulation has no declination model. Heading stays
invalid. Other values, including combinations of frames, keep the native path.
Enable simulation before launching an app whose
availability check would otherwise prevent subscription.

### Raw sensors

Each raw sensor requires its own simulation switch. Device Attitude alone
supplies a stationary pose and gravity (0, 0, −1 g face up). With the panel
off, the simulated pose is face up. The Accelerometer panel adds device-axis
acceleration to gravity. The Magnetometer panel sets the reference field.
At +90° yaw, (20, 0, −40) µT becomes (0, −20, −40) µT. When disabled, the
magnetometer contributes an uncalibrated zero field to CMDeviceMotion.

Any one of the four panels enables CMDeviceMotion so apps can read linear
acceleration and calibrated rates or fields independently. Disabling all four
restores native availability. SpringBoard orientation and Core Location heading are independent.

The Gyroscope panel controls body rates, via
`com.vphone.motion.gyroscope.changed`. Each raw sensor supports polling and
callbacks with a separate subscription per manager. Configuration writes
change the next sample without generating extra timer ticks. Run
`make -C VPhoneGuestComponents test-raw-motion` to exercise all three.

Per-manager timers honor intervals at 1–200 Hz (unset: 60 Hz). Callbacks run on
the app's NSOperationQueue, outside session locks. At most one simulated
delivery is queued; a suspended queue cannot accumulate samples. Generations
discard deliveries after stop/restart/mode changes. Samples support independent
copies, secure coding and relative quaternion multiplication. Weak timer
captures and cancellation prevent a timer retaining a released manager.
Enabling/disabling an existing subscription switches between simulation and
retained native implementations, including native availability when disabled.
Native stop is forwarded only for a subscription previously forwarded to
native start. A new or purely simulated subscription never initializes native
Core Motion by stopping it; repeated stops remain local after native shutdown.

### Barometric pressure and relative altitude

**Features → Motion Sensors → Barometer & Altimeter…** links pressure and
altitude using the ISA troposphere model. The `motion_altimeter` capability
exposes `motion.altimeter.get` and `motion.altimeter.set`. The latter accepts
`pressure_hpa` from 300 to 1100 and an optional Boolean `enabled`.

Each simulated CMAltimeter subscription reports pressure in kPa once per
second. Its first delivered sample sets the zero point for relative altitude
in metres. Disabling simulation pauses delivery. Re-enabling it preserves
that reference until the app restarts the subscription.

Start and stop serialize on a private session per manager. Restart stops an
active native subscription before switching to simulated delivery. Stop
cancels the timer and pending operation immediately. A generation check
rejects stale work after restart. The app handler runs outside the lock.

Run `make -C VPhoneGuestComponents test-raw-motion` to check the baseline,
authorization, secure decoding, pending callbacks and native start/stop balance.

### Lock order

The original app gate matched every path containing `.app/`, so SpringBoard
(`/System/Library/CoreServices/SpringBoard.app/SpringBoard`) loaded the hook
too. The respring fix described below now excludes system UI services; the
lock-order rule still applies to regular app consumers. Core Motion's
`-[CMMotionManager setDeviceMotionUpdateInterval:]` (and
other methods) hop synchronously to its `com.apple.CoreMotion.MotionThread`,
and blocks on that thread call the public getters, such as
`isDeviceMotionActive`, on the same manager. The first version held the
session lock around the native setter and took it again in the getters. On
iOS 26.6.2 that froze SpringBoard on every boot after data migration: the main
thread builds the Home Screen's parallax (`SBRootFolderView
_updateParallaxSettings` → `_UIMotionEffectCoreMotionEventProvider init`),
which sets the interval, while the MotionThread waits in `VPhoneActive`. The
screen stayed black, Setup.app was killed by its 20 s launch watchdog waiting
for SpringBoard, any vphoned call that needs SpringBoard (`screen.unlock`,
`apps.foreground`, a respring) hung, and template setup boots failed at
setup-skip. 27.0's setter has the same synchronous hop, so the order matters
there as well even though no 27.0 boot was seen to hang.

The rule since: no hooked getter waits for a lock that a caller of a native
method may hold. `active`, `frame` and `latest` are atomic and the getters
read them without the session lock; the setter calls the native method before
it takes the lock; sessions are found through the associated object and
created under a private `os_unfair_lock`, never `@synchronized` on the manager.
`AttitudeLockOrderTests` (part of `make test-attitude`) replaces the native
setter, start and stop with stand-ins that wait for a second thread calling
the getters, and fails without the rule.

### Configuration transport

vphoned serializes publication/readback and persists one dictionary,
`VPhoneAttitudeConfiguration`, in mobile's `com.apple.backboardd` preferences.
It packs angles and enabled in one 64-bit Darwin notification state,
`com.vphone.motion.attitude.changed`. Apps read this atomic state without
cross-sandbox preferences/file access. Transport quantizes to 0.001° (maximum
0.0005° error); persisted/RPC values retain input precision. vphoned seeds
notifyd at startup; new app readers immediately read the latest state.

`provider_installed` only reports the dylib's presence. It does not prove a
target app loaded the hook or received samples. Check SystemHook's app-PID
`attitude-hook=... result=loaded` log and the actual Core Motion consumer.

## Selection and verification

cfw install/update-environment follows selection and records the guest receipt.
No-plan legacy VMs do not opt in. Blocking removes the added file; live hash
sync replaces installed selected copies only. Relaunch apps after changing the
library. A changed SystemHook still requires reboot; no UI daemon is restarted
for attitude updates.

Host checks: `make -C VPhoneGuestComponents test-attitude` tests malformed
configuration, packed-state boundaries, quaternion/matrix/gravity, copy,
relative attitude and secure coding. Its real host Core Motion runtime test
covers all start overloads, polling, callback delivery, live toggle, snapshots,
interval setting, bounded backlog and suppression after stop, using a separate
Darwin notification name. The shared editor harness
`zsh VPhoneExecutable/VPhoneVirtualization/Tests/run-gyroscope-tests.sh` covers
sequencing/retry/reconnect and attitude-specific bounds. Catalogue tests cover
version gating, blocking, preset reachability and manifest invariants.

2026-10-08: sample and live hook tests passed, shared editor tests passed,
55 catalogue/model tests in seven suites passed, and the full VPhone Debug
bundle built successfully. Bundle admission and strict deep signature verification
passed; the built zh-Hans strings include 设备姿态 and 俯仰.

Guest acceptance is manual, as requested: update guest, relaunch a consumer,
enable simulation, compare polling/callback Euler radians, quaternion and
gravity at zero and single-axis 90° poses. Check reset/disable while subscribed,
stopped-manager silence, and relaunch after blocking the patch. Host runtime
checks do not establish guest injection/sandbox acceptance or every app's API.

## SpringBoard respring investigation (2026-10-09)

The reported black screen followed by the Lock Screen is a SpringBoard crash,
not a VM reboot. Reports `SpringBoard-2026-10-09-194121.ips` and
`SpringBoard-2026-10-09-194251.ips` on iOS 27.0.1 (24A446), cloudOS 26.4,
both show `EXC_BAD_ACCESS` / `SIGSEGV` at address `0x10` on
`com.apple.CoreMotion.MotionThread`. The main thread waits in native Core
Motion from `-[VPhoneAttitudeSession stop]`, called by
`startWithFrame:queue:handler:` → `VPhoneStartCallback` → UIKit's
`-[_UIMotionEffectCoreMotionEventProvider startGeneratingEvents]`.
Both reports list `/usr/lib/libvphoneattitude.dylib` in SpringBoard.

The `.app/` injection gate admitted
`/System/Library/CoreServices/SpringBoard.app/SpringBoard`. Separately, every
new simulated subscription called native stop despite never having called
native start. The reports establish that this path reached guest Core Motion
and crashed its motion thread. The console's CloudKit preferences denial,
RunningBoard faults and “No accelerometer” message do not supply the crash
stack; the last message is consistent with the sensorless guest.

Fix: exclude system UI services in both loaders and guard native stop with
the session's native-start tracking. The sensorless lifecycle harness fails
the `stops == 0` assertion before that guard and passes after it. It covers
stop before start, simulated start/restart/stop, repeated stop, native forwarding
of unsupported reference frames, and native-to-simulated switching. Existing
real host hook tests still cover callbacks, polling and live enable/disable.
The upstream MotionThread lock-order regression test passes alongside the
sensorless lifecycle and process-exclusion tests.
Injection tests cover SpringBoard, AccessibilityUIServer, relocated SpringBoard,
Settings and a container-installed consumer.
The lifecycle executable is also run from a `/System/Library/`-shaped
SpringBoard path to verify that the dylib constructor leaves native methods
intact. All host attitude/injection checks and 51 catalogue/model tests in six
suites passed; the attitude and SystemHook dylibs cross-compiled for iPhoneOS.
The full VPhone Debug bundle built successfully, passed bundle admission and
strict deep signature verification.

Deployment acceptance remains pending: build and install the new bundle,
update the stopped guest's environment and boot it. Confirm the new
SpringBoard PID has no `attitude-hook=... result=loaded` entry, enable/edit/
disable attitude while opening/closing apps and locking/unlocking, and check
that no new SpringBoard crash reports appear. Confirm a regular consumer still
receives the expected polling and callback poses. Reboot is needed to apply
SystemHook; replacing a dylib cannot unhook a process that already loaded it.

ABI sources: Xcode iPhoneOS SDK CMMotionManager.h, CMAttitude.h, CMDeviceMotion.h,
system notify.h, Apple [CMAttitude](https://developer.apple.com/documentation/coremotion/cmattitude)
and [CMDeviceMotion](https://developer.apple.com/documentation/coremotion/cmdevicemotion).
No Hopper-derived offset or private initializer is used.
