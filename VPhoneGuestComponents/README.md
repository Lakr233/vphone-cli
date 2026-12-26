# Guest components

`make -C VPhoneGuestComponents package` cross-compiles guest components with
Xcode's iPhoneOS SDK (the HomePod adapter uses the tvOS SDK). The archive contains signed arm64e binaries, the camera
hook and MISFix filter plists, and the GPU provenance note:

| Component | Archive contents |
| --- | --- |
| Camera app hook | `camfix/libcamfix.dylib`, `camfix/libcamfix.plist` |
| Camera daemon hook | `vcamcaptured/libvcamcaptured.dylib`, `vcamcaptured/libvcamcaptured.plist` |
| Install-gate filter (MISFix) | `misfix/libmisfix.dylib`, `misfix/libmisfix.plist` |
| Haptics fix | `hapticsfix/libhapticsfix.dylib` |
| Battery health fix | `batteryhealthfix/libbatteryhealthfix.dylib` |
| DeviceHub fix | `devicehubfix/libdevicehubfix.dylib` |
| Device name pin | `devicename/libdevicename.dylib` |
| Settings suggestions filter | `prefsfix/libprefsfix.dylib` |
| Sign-in sheet filter | `signinfix/libsigninfix.dylib` |
| iOS 16 desktop bring-up | `ios16desktop/libvphoneios16desktop.dylib`, `ios16migration/libvphoneios16migration.dylib` |
| iOS 17 desktop bring-up | `ios17desktop/libvphoneios17desktop.dylib` |
| Virtual gyroscope | `gyroscope/libvphonegyro.dylib` |
| Gravity accelerometer | `accelerometer/libvphoneaccelerometer.dylib` |
| Virtual hinge angle | `hinge/libvphonehinge.dylib` |
| Foldable SpringBoard guard | `foldguard/libvphonefoldguard.dylib` |
| Foldable inner display | `folddisplay/libvphonefolddisplay.dylib` |
| Device attitude | `attitude/libvphoneattitude.dylib` |
| iPhone product type for apps | `producttype/libvphoneproducttype.dylib` |
| UIKit memory warning | `memorywarning/libvphonememorywarning.dylib` |
| Cellular services | `cellular/libvphonecellular.dylib` |
| HomePod display identity | `homepoddisplay/libvphonehomepoddisplay.dylib` |
| HomePod, Apple TV 4K and Vision Pro cryptex staging | `cryptexstaging/libvphonecryptexstaging.dylib` |
| HomePod install persona | `homepodpersona/libvphoneinstallpersona.dylib` |
| HomePod install-gate filter | `homepodmisfix/libvphonehomepodmisfix.dylib` |
| HomePod setup maintenance | `homepodsetup/vphone-homepod-setup`, `homepodsetup/com.vphone.homepod-setup.plist` |
| Apple TV setup focus | `tvsetupfocus/libvphonetvsetupfocus.dylib` |
| Launchd hook | `launchhook/launchdhook-vphone.dylib` |
| Process injection bridge | `systemhook/SystemHook-vphone.dylib` |
| GPU compiler plugin | `gpu/libAppleParavirtCompilerPluginIOGPUFamily.dylib` |
| PCC GPU driver | `gpu/README.md` (source and extraction flow; no Apple binary) |
| Virtio sound HAL plugin | `virtiosound/VPhoneVirtIOSound.driver` |

The archive is a local build artifact, not a VM bootstrap. `cfw install` places
the launchd hook, SystemHook, and camera hooks in `/usr/lib`, and the
vphoned environment update replaces changed copies in a running guest. SystemHook
loads `libvcamcaptured.dylib` into `/usr/libexec/cameracaptured` and
`libcamfix.dylib` into apps that have AVFoundation loaded; neither camera hook
needs ElleKit or a bootstrap. Together they publish two cameras, Back and
Front, each with its own frame file. It loads `libhapticsfix.dylib` into SpringBoard,
where UIKit's feedback engine would otherwise die on the haptics hardware no
VM has. Both spawn hooks insert `libbatteryhealthfix.dylib` into Settings beside
SystemHook; it completes the internal battery's power source description with
the health keys a real battery has and answers the two questions only battery
hardware can, so Battery Health shows a healthy battery instead of loading
forever. Both also insert `libdevicename.dylib` into configd and lockdownd
(lockdownd takes it after `libmisfix.dylib`). It acts only when vphoned has
stored a name in `/var/db/vphone/devicename.plist` (the host sends the VM's
name after every connect): configd then publishes that name as the device name
and lockdownd refuses renames, while `preferences.plist` keeps the guest's own
name. See
`Research/Guest/device_name_pinning.md`.
After a bootstrap installs ElleKit, the launchd hook
inserts SystemHook into `xpcproxy`, bootstrap executables, and apps started
directly by launchd. Inside `xpcproxy`, SystemHook carries itself into the
final executable through `posix_spawnp`. Injected App and bootstrap processes
carry the hook to their child executables through `posix_spawn`, `posix_spawnp`,
and `execve`. SystemHook loads the selected bootstrap's
`usr/lib/TweakLoader.dylib` in App and bootstrap processes when it exists;
ElleKit owns tweak selection and loading. Before `dlopen`, SystemHook checks
that a RootHide `TweakLoader.dylib` and its in-root dependencies carry either a
real CMS signature or `CS_ADHOC` (`Shared/RootHideDylibSignature.c`),
re-signing CMS-less `ldid` libraries atomically when writable and skipping the
`dlopen` rather than letting TXM `selector 38` kill the host otherwise;
`launchdhook` (PID 1) and `vphoned` repair RootHide dylibs proactively as root.
It logs PID and executable path to
`/var/mobile/Library/Caches/vphone-systemhook.log`, falling back to the app's
own `Library/Caches` when sandboxed.
`DISABLE_TWEAKS=1` and the safe-mode flags skip injection.
While a bootstrap is installed, both spawn hooks also triple the jetsam memory
limits a spawn carries, with Dopamine's exclusions, and restore the caller's
attributes afterwards (`Shared/JetsamLimits.h`).
Irisin installs ElleKit's own `TweakLoader.dylib` in the selected bootstrap.
The required GPU bundle is extracted from the selected PCC firmware by
`vphone-cli fw prepare` and copied into the VM during JB installation. No
Apple GPU binary is stored in this directory, the archive, or the shipped bundle.

See `Research/Guest/virtual_camera_transport.md` for the camera transport
validation and the hook installation prerequisites.

`system-backboardd-cfw-gyroscope` installs the optional gyro provider into
`/usr/lib`. SystemHook loads it only in backboardd; it publishes a HID service
using vphoned's `motion.gyroscope.set/get/clear` configuration. A live update
replaces installed copies only and requests a reboot without restarting the
UI daemon. `make test-gyroscope` checks its configuration transport. For the app-facing
Core Motion path, see `Research/Guest/virtual_gyroscope.md`.

`system-backboardd-cfw-accelerometer` installs a stationary gravity HID service
in backboardd, selected independently of the gyro and app attitude providers.
It matches the built-in accelerometer usage (`0xff00`, `3`), emits real
accelerometer events on the requested report interval, and retains the device
pose selected by `display.rotation` across SpringBoard relaunches. A native
queue bridge supplies classified device orientation where the virtual board's
motion stack never subscribes to raw HID samples. The same library recomputes
SpringBoard's orientation gates after seeding the real backlight state. The read
form of `display.rotation` includes its configuration and provider status.
`make test-accelerometer` exercises gravity axes, the real HID event factory,
subscription changes and stale service callbacks without registering a host
sensor. See `Research/Guest/springboard_orientation_stuck.md` for evidence and
the language-change regression boundary.

`system-backboardd-cfw-hinge` installs `libvphonehinge.dylib`, also selected
independently and loaded in backboardd and locationd. It publishes Apple's VM host
controls (primary usage page 0xFF61, usage 0x5B) and sends the angle and
device orientation configured by `display.posture` and `display.rotation` as
vendor-defined events carrying `IOCFSerialize`d `hinge-slider-control` and
`orientation-picker-control` dictionaries. locationd's device-state relay
turns them into the hinge-angle and device-state services CoreMotion reads
(`CoreMotion_DeviceStateRelay_Crane` 0xFF0C/0x21 and `_DeviceState`
0xFF0C/0x22), and SpringBoard and CoreDevice's hingeAngle stream read
CoreMotion. The relay only runs when the device tree carries the foldable
board's own product-id (`preboot-cfw-devicetree_foldable_product_id`), so on
any other guest the service sits unread. On an iPhone Duo it also detours
backboardd's HID server (`_io_hideventsystem_dispatch_event`) to take the
DeviceHub hinge-slider event a client without the event-dispatch
entitlement sends (WebDriverAgent's `POST /wda/device/hingeAngle`) and
dispatches it on that service. The hinge resends a resting angle every few
seconds, which is how a CoreMotion client started since gets one: CoreMotion
on a VM has no hinge device to read an angle from. iOS 27.2's relay skips an
angle equal to the one it holds, so in locationd the hinge has the relay pass
that angle on in one step (`Hinge/VPhoneHingeRelayResend.h`). Foldable guests
only; `make test-hinge` checks the configuration transport, the relay resend
against stand-in classes and, on a Mac, the dictionaries' serialization round
trip, size and vendor-defined event, and which client-dispatched events the
hinge takes.

`system-apps-cfw-memory_warning` installs `libvphonememorywarning.dylib` on
iOS 18 and later. The guest targets one verified foreground PID. On the main
queue, the app ignores duplicate requests, requests older than one second
and requests received while inactive. It calls UIKit only if
`_performMemoryWarning` has the expected signature and acknowledges the
request after the handler returns. A two-second timeout means delivery was
not confirmed. It does not cancel a handler already running. Verified on
iOS 27.2. Run `make -C VPhoneGuestComponents test-memory-warning` and
`zsh VPhoneDaemon/Tests/run-memory-warning-tests.sh` on macOS.

`system-apps-cfw-attitude` installs `libvphoneattitude.dylib`, loaded by
SystemHook into apps. It supplies a stationary Core Motion pose through
`motion.attitude.set/get/clear`, independently of gyro angular velocity.
System UI services under `/System/Library/` and SpringBoard copies are excluded
by both SystemHook and the attitude dylib itself. Purely simulated subscriptions
never call native Core Motion stop before native start.
Removing the selected library and relaunching apps reverts the hook.
`make test-attitude` checks samples and the actual host Core Motion subscription
runtime. Run `make test-raw-motion` for the independent accelerometer,
gyroscope and magnetometer streams. It also checks barometric pressure and
per-session relative altitude. On iOS 27.2 with PV3, phyphox received
updates from all three panels at launch and during recording. See
`Research/Guest/virtual_attitude.md` for the manual checks.
`system-apps-cfw-product_type` installs `libvphoneproducttype.dylib`, loaded by
SystemHook into the same apps as the attitude hook and into SpringBoard and
backboardd, and `/usr/lib/libvphoneproducttype.plist` beside it. There it detours
MobileGestalt's `MGGetProductType` with MISFixDetour to answer the type
`cfw install` read from MobileGestalt's own product table for the iPhone's
product-id. The guest's device tree keeps the VM's product-id, whose type the UI
frameworks do not know, so the Phone keypad and other layouts fell back to their
smallest size; presenting the iPhone's product-id in the tree instead crash-loops
backboardd on the secure indicator. Without the plist the dylib changes nothing.
`make test-product-type` checks how the plist is read. See
`Research/Guest/iphone_product_type.md`.

The virtio sound plugin is the CoreAudio half of the VM's virtio-snd device,
which iOS ships no driver for. audiomxd loads it when the kernel publishes
`AppleVirtIOSound`, and it publishes a speaker and a microphone device.
`make test-virtiosound` checks its format choice, its rings and how captured
frames are served, on the host. See `Research/Guest/virtio_sound.md` and
`Research/Guest/virtio_sound_microphone.md`.

`system-systemhook-cfw-ios18_gpu_transport` links the iOS 18 GPU transport into
SystemHook. While `/usr/lib/vphone-ios18-gpu` exists it detours IOKit's service
open and close and its two call entry points with MISFixDetour, and translates the
calls of IOGPU device clients only: method 6 is answered locally, 7 to 255 move
down by one, and the resource-create and paravirtual device-info replies are
repacked to iOS 18's layout. `cfw install` writes the marker only for iOS 18.6
on cloudOS 26.1, over the iOS release's own driver. `make test-ios18-gpu` checks
the rules. See `Research/Guest/ios18_gpu_transport.md`.

`FlutterRemapFix` is linked into SystemHook for early handling of a specific
Flutter AOT callback remap permission mismatch. It checks canonical same-bundle
images, native parameters and actual permissions before making a private copy
and transitioning RW to RX. It does not alter kernel policy. Tests and coverage
limits are in `Research/Guest/flutter_aot_remap_compatibility.md`.
