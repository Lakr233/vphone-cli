[DeviceHub screen viewing](../devicehub_screen_viewing.md)

# What stopped it

Each version stopped at a different place, and a 27.x iPhone stopped at all
four:

| Stage | Symptom | Affects | Fixed by |
| --- | --- | --- | --- |
| DDI mount | "connected (no DDI)" for good | 27.x | `cryptexd` hook |
| Feature query | `supportedFeatures: 0`, view spins | every guest | `dtremotedisplayd` hook |
| Capture display | stream starts, view stays black | 27.x | conditional IOMFB dispatch |
| Display metadata | screen drawn over the bezel corners | 27.x iPhone | `dtdeviceinfod` hook |

## iOS 27: the DDI does not mount

CoreDevice personalizes the cryptex DDI (TSS succeeds) and hands it to the
guest, then nothing more happens. The device stays "connected (no DDI)" and
DeviceHub logs `No providers can handle Display ID: 1 … (bootState: Booted,
ddi: false)`. The guest's `cryptexd` says why:

```text
[protex] set protection class: [1: Operation not permitted]
[protex] copy asset: im4m: [1: Operation not permitted]
[protex] copy assets failed: [1: Operation not permitted]
[codex] system: staging failed [1: Operation not permitted]
```

In `__protex_stage_continue` (`/usr/libexec/cryptexd`, 27.0.1) each staged
asset is opened `O_RDWR` and given class D with
`fcntl(fd, F_SETPROTECTIONCLASS, 4)`. A failure other than `ENOTSUP` (45)
aborts staging, and the guest returns `EPERM`. iOS 26 guests mount the DDI
without this.

## Every guest: no media stream features

DeviceHub asks the device for its media stream features before it starts a
stream (`MediaStreamGetSupportInfoActionDeclaration`, forwarded to the device
feature `com.apple.coredevice.feature.getmediasupportinfo`) and repeats the
question with backoff (1 s, 2 s, 4 s … 30 s) until the answer is non-empty. A
guest answers every time with

```text
SupportInfo: supportedFeatures: 0 (No supported features are available:  (Raw Value: 0),
    avcFrameworkVersion: Optional("2215.5.1"), coreDeviceVersion: nil)
```

and DeviceHub logs `No framebuffer provider found for Display ID: 1 —
creators tried: [… AVConferenceDisplayViewFramebufferProviderCreator=
canProvideView:false …]`. The Mac reports its own features as
`Primary video display mirrored output stream, System audio output stream,
Display information (Raw Value: 140)`.

The answer comes from the DDI's `dtremotedisplayd`
(`/System/Developer/usr/libexec/dtremotedisplayd`, LaunchDaemon
`com.apple.coredevice.dtremotedisplayd`, user `mobile`). Its remote service
`com.apple.coredevice.displayservice` carries `getmediasupportinfo`,
`getmediastreamserverstatus`, `startaudiooutput`, `startvideooutput`,
`startmediastream` and `stopmediastream`. It returns
`MediaStreamSupportedFeatures.current` from the DDI's
`CoreDeviceUtilities.framework`
(`$s19CoreDeviceUtilities28MediaStreamSupportedFeaturesV7currentACvgZ`).

`current` builds a `CurrentDevice` and calls
`forDeviceInfo(osBuildUpdate:platform:deviceType:isVirtualDevice:mode:isProductionFused:hasInternalOSBuild:hasInternalDDI:)`.
Its log strings name the policies, and none of them is a capability check:

- `Remote control restricted. Device is customer-restricted (production
  fused, customer OS, customer DDI) and running pre-27.0 OS`. The predicate
  `CurrentDevice.isCustomerRestricted(isProductionFused:hasInternalOSBuild:hasInternalDDI:)`
  disassembles to `isProductionFused && !hasInternalOSBuild &&
  hasInternalDDI == false`. Every 26.x guest is refused here.
- `Remote control is only available on iOS 27.0, watchOS 27.0, or tvOS 27.0
  or later.`, shown when the device is not an iPhone, Apple Watch or Apple TV.
  Every iPad guest is refused here, whatever its version.
- A per-build table (`MediaStreamSupportedFeatures.MinimumVersions`) keyed by
  build, platform and device type, which also takes `isVirtualDevice`.

The guest does not persist the info-level `inputs:` line, and the hook replaces
the answer on every version, so the branch a 27.x iPhone would take on its own
was not observed. `current` also returns no features when `CurrentDevice.init`
cannot build the device identity (version number, build update, device type);
there is no compositor-readiness gate in it.

Feature bits (`MediaStreamSupportedFeatures` static getters):

| Bit | Meaning |
| --- | --- |
| `0x4` | primary display mirrored output (screen sharing) |
| `0x8` | system audio output |
| `0x40` | virtual external / secondary virtual display output |
| `0x80` | display information |
| `0x100` | video output by display ID |
| `0x200` | screenshot capture |

`devicectl device capture screen-record` is a separate feature
(`com.apple.coredevice.feature.screenrecording`) that a guest does not list,
so it is no way around this.

## iOS 27: the capture display is black

With the DDI mounted and features reported, a 27.0.1 stream starts but shows
black, and the guest's `FigVirtualDisplayProcessor` reports `Submits 0 /
Encodes 0`. backboardd logs, about fifty times a second:

```text
[WindowServer] display 2 get_wireless_surface_options returned error e00002d5 / e00002be
[WindowServer] display 2 swap_end returned error 10000003
```

Display 2 is the capture display the stream adds. `10000003` is
`MACH_SEND_INVALID_DEST`.

The cause is the iOS 27 force-kern patch (row 11 of the guest DSC table in
`Research/0_binary_patch_comparison.md`). iOS 27 presents the paravirtual
main display through IOMobileFramebuffer's in-process `_virt_Swap*` path,
which never reaches the 26.4 kernel's paravirtual GPU. The patch therefore
sent every public `_IOMobileFramebufferSwap*` call to `_kern_Swap*`, which
calls the kernel userclient. The capture display, however, is a genuine
virtual display: it has no userclient port, so its kernel swaps fail, and its
frames never reach the in-process consumer that `_virt_SwapEnd` hands surfaces
to. `get_wireless_surface_options` then has nothing to return
(`e00002be` is `kIOReturnNoResources`, `e00002d5` `kIOReturnBusy`).

Every `_kern_Swap*` implementation loads the connection's IOConnect port from
`[x0, #0x14]`. That port is non-zero for the paravirtual main display and zero
for the capture display.

## iOS 27 iPhone: no framebuffer mask

DeviceHub draws the screen inside a device chrome and clips it with a
framebuffer mask. The DDI's `dtdeviceinfod` (not `dtremotedisplayd`)
implements the DisplayInfo and DisplayInfoUpdates actions. It reads
`MGCopyAnswer("DisplayExtendedProperties")` and otherwise falls back to
`ChromeIdentifier` and `FramebufferIdentifier`. On the 27.0.1 guest these
answer `null`, `com.apple.dt.devicekit.chrome.phone11` and `null`. With a
chrome but no mask, DeviceKit falls back to a rounded rectangle and the
content runs over the bezel corners.

`/Library/Developer/DeviceKit/chrome_map.plist` maps `iPhone17,1` to `phone11`
with mask `4E5532ED-1470-47D1-BDF4-7AA90C26957A` (and `iPhone17,3` to
`phone9` with `A6AC96E7-…`). It has no entry for the guest's `iPhone99,11`.
`DeviceTreeGuestDevicePatches` deliberately keeps the virtual
`framebuffer-identifier` while copying the real board's chrome properties, so
the device tree is not the place to fix this. Matching the guest's resolution
to an iPhone 16 (1179x2556) did not change the overflow either.
