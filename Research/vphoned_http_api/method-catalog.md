[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Method catalog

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
| Display, audio | `display.pose` (read-only SpringBoard pose snapshot: orientation, device_orientation, hinge, tabletop; reports unavailable for an unsupported ABI), `display.modes` (read-only CoreAnimation display bounds, native size, current/available modes, and virtual-mode selector availability; availability does not prove a mode change is supported), `display.brightness {value?}`, `display.rotation {orientation?}`, `display.posture {hinge, orientation?, tabletop?}` (a foldable guest's pose through SpringBoard's test-automation override, see below; capability `device_pose`), `display.orientation` (SpringBoard's interface orientation without a screen capture, for polling; `degrees` is null while SpringBoard has no answer; `device_degrees` is the way the device is held in the interface degrees that match it, which differs from `degrees` while the app in front or the rotation lock keeps the interface from following: the gravity provider's, present while it runs, and on a foldable that of SpringBoard's pose; on a foldable `fold_angle` is the virtual hinge's angle, or before the first fold that of the posture the guest started in, so a host can follow folds it did not ask for, and `screen_off` whether the panel is dark, so a host can keep the panel's frame from before off its window as it comes on (SpringBoard has the screen off and FoldDisplay saw the panel go off since it was last lit; the always-on Lock Screen keeps the panel on and is not dark); capability `display_orientation`), `display.rotation_lock {locked}`, `display.auto_lock`, `display.auto_lock.set {seconds}` (writes the mobile UserSettings input through cfprefsd and posts profiled's effective-settings notification, and returns an immediate readback; the caller must verify the effective value), `screen.unlock {passcode?, timeout_ms?}` (the display on and the Lock Screen passed, see below; capability `screen_unlock`), `audio.volume {value?, category?}`, `audio.state`, `audio.host_latency {seconds?}` (`{seconds}`, plus `changed` after a set: the Mac output latency the sound plugin adds, see below; capability `audio_host_latency`) |
| Input | `input.touch`, `input.hid {page, usage, down?, long_press?}`, `input.button {name}`, `input.key {name}`, `input.type {text, delay_ms?}`, `input.paste {text}`, `input.tap`, `input.double_tap`, `input.long_press`, `input.swipe {from: [x, y], to: [x, y], seconds?, steps?}`, `input.drag {points}` (answers `count`), `input.touch_sequence {events}` — gesture coordinates are screen points; `input.pointer {x, y, seq?, buttons?}`, `input.scroll {phase, dx?, dy?, x?, y?}` (capabilities `pointer_scroll` and `pointer_buttons`, see below) |
| UI | `ui.tree` (alias `accessibility.tree`), `ui.element_at`, `ui.tap_element`, `ui.element.activate {selector, action?}`, `ui.element.focus {selector}`, `ui.element.set_value {selector, value}`, `ui.element.attributes {selector}` (selector: `text`, `identifier`, `role`, `match?`, `index?` or `path`), `ui.wait`, `ui.wait_gone`, `ui.ocr {languages?, min_confidence?}`, `ui.describe`, `screen.screenshot {max_dimension?, quality?, region?}`; `accessibility.get {feature?}`, `accessibility.set {feature, value}` (see "Element actions and accessibility settings") |
| Processes | `processes.list {filter?, limit?, cursor?}`, `processes.kill {pid, signal?}` **force**, `processes.spawn {executable, arguments?, timeout_ms?, max_output_bytes?, max_capture_bytes?}`, `processes.output {output_id, stream, offset?, limit?, binary?}`, `processes.output_release {output_id}`, `memory.jetsam`, `memory.pressure` (only the three kernel memory sysctls, for polling) |
| launchd | `services.list {limit?, cursor?}`, `status`, `print`, `dump {limit?, cursor?}`, `disabled`, `start`, `enable`, `load`, `profile` (see below), `kickstart {label, kill?}` (`launchctl kickstart`, capability `service_kickstart`, see below); `services.stop`, `disable`, `remove`, `signal`, `unload`, `profile.apply {profile, groups?, allow?}` **force**, and `kickstart` with `kill` **force**; `launchd.getenv`, `setenv`, `unsetenv`. On tvOS, which never enables user sessions, they read the system domain alone; before icli 0.8.6 the foreground-user lookup trapped there and killed vphoned |
| Logs | `logs.syslog {seconds, process?, level?, max_lines?, subsystem?, category?, message_contains?}` (a bounded capture of at most 60 s; filters apply before the line cap), `logs.crashes {bundle_id?, limit?, cursor?}`, `logs.crash {path}` |
| HomeView distance | `homeview.distance.get`, `homeview.distance.set {mode, reset_environment?}` (capability `homeview_distance`; near/standard/far map to native detail2/1/0; automatic requires `reset_environment:true` and clears persona, display-style, detail and backlight overrides together). Unknown ownership is `mode:"unknown"`, `override_active:null`; readback does not prove a rendered UI change. |
| Darwin notifications | `notify.post {name, state?}` (`postDarwinNotification`; `state` is a UInt64, as a number or a decimal string, stored before the post), `notify.state {name}` (`darwinNotificationState`) |
| Network, security | `network.capture {seconds, interface?, filter?}` (writes a pcap in the guest scratch directory), `network.ipv4.get {interface?}`, `network.ipv4.set {interface?, method, address?, subnet_mask?, router?, dns?}`, `network.hostname.get`, `network.hostname.set {local_host_name?}`, `device.name.get`, `device.name.set {name}` (see below), `network.static_names.get`, `network.static_names.set {entries}`, `network.resolve {host, family?, port?, first_only?, timeout_ms?}` (see below), `security.ssl_killswitch` |
| Apps | `apps.list {bundle_id?, filter?, limit?, cursor?}`, `search`, `refresh`, `launch`, `terminate`, `foreground`, `open_url`, `install`, `info`, `binary`, `data_dir`, `url_schemes`, `handlers`, `registration`, `register`, `network_policy {repair?}`; `apps.uninstall`, `unregister`, `unregister_dir` **force**; `apps.removed_system`, `apps.remove_system {bundle_ids, backup?, respring?}` **force**, `apps.restore_system {bundle_ids?, respring?}` **force** (removable system apps, see below) |
| OTA Apple app programs | `ota.apps.status`, `ota.apps.apply {force:true, removed_bundle_ids?:[]}` (capability `ota_system_apps`; reconciles removed Apple app registrations including placeholders against valid removal backups, then updates retained programs from the installed 24A446 payload; no caller-selected paths or third-party IDs; an omitted baseline infers only absent/placeholder apps, never installed apps; preserves user-data/group containers and original removal backups; see [the OTA runbook](../Restore/data_preserving_full_ota.md#preserve-removed-system-apps-2026-10-25)) |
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
when it is older than the Preboot `devicetree.img4` the guest booted or when
its cached `MainScreenStaticInfo` pitch disagrees with
`IOMobileFramebufferGetDotPitch`: its answers were worked out from an older
tree or display descriptor (`VPhoneDaemon/Daemon/GuestMobileGestaltCache.swift`). Running processes keep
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
[the trusted darwinOS note](../Firmware/trusted_darwinos_cryptexes.md).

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
`/var/preferences/SystemConfiguration/preferences.plist`, through IcliKit
(`VPhoneDaemon/Daemon/GuestAPI+NetworkConfig.swift`). Both return
`{interface, service, method, managed, address?, subnet_mask?, router?, dns}`;
`set` adds `changed`. `set` with `method: "manual"` needs `address`,
`subnet_mask` and `router`, and takes `dns` as an array; it commits and applies
the preferences, so the address changes at once and survives a reboot. A
manual configuration vphoned writes is marked `VPhoneManaged` in the service's
`IPv4` and `DNS` dictionaries, and keeps the DNS settings it replaced
(`VPhoneOriginalDNS`). `method: "dhcp"` undoes only a marked one, and brings
those DNS settings back; an address the user set in the guest's own Settings is
left alone and reported with `changed: false`. Without `dns`, `manual` leaves
the DNS settings as they are. `vphone-vm` calls `set` after every connect with the
setting its network plan derived from the VM's `config.plist`
(`VPhoneNetworking.plan`), so the guest is held to that address.

`network.hostname.get` and `network.hostname.set` read and write the guest's
mDNS name, `System/Network/HostNames/LocalHostName` in the same preferences;
both return `{local_host_name, managed}`, and `set` adds `changed`. `set` with a
`local_host_name` (one DNS label) replaces the name and records the one it
replaced; `set` with none or null puts that one back. A name vphoned did not set,
or one chosen in the guest since, is never changed by a null. `vphone-vm` calls `set` after every connect with the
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
saves them and registers them again when it starts and when mDNSResponder has
restarted; `get` lists the ones set, also while mDNSResponder has not
registered them yet.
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
