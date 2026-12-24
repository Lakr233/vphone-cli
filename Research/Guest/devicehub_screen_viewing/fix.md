[DeviceHub screen viewing](../devicehub_screen_viewing.md)

# The fix and its validation

## The fix

### `libdevicehubfix.dylib`

`VPhoneGuestComponents/DeviceHubFix/libdevicehubfix.c`, installed as
`/usr/lib/libdevicehubfix.dylib`. Both spawn hooks insert it into four
processes only (`vpIsDeviceHubFixTarget` in `Shared/InjectionEnvironment.h`):

- **`cryptexd`**: interposes `fcntl`. An `EPERM` from `F_SETPROTECTIONCLASS`
  is reported as `ENOTSUP`, which takes the path `cryptexd` already has for a
  filesystem without protection classes. Every other call and failure is
  untouched. It also interposes `cryptex_signature_lock_with_sep`: the exact
  `com.apple.security.cryptex.posix` error 104 (`ENOTRECOVERABLE`) is dropped
  when the info asset is the developer disk image, so the verified mount is
  kept. This is the HomePod shim's rule (see
  [developer_disk_images.md](../developer_disk_images.md)) for iPhone guests.
- **`dtremotedisplayd`**: interposes `MediaStreamSupportedFeatures.current`,
  which answers `0x184`: `0x8c`, what a Mac host reports for itself (the host
  intersects it with its own), without system audio `0x8` (the VM window
  plays the guest's audio already, and DeviceHub played it a second time),
  plus video output by display ID `0x100`, which an iPhone Duo's inner panel
  streams through (see
  [iPhone Duo](duo-fold.md)); and `CurrentDevice.isCustomerRestricted`, which
  answers false. The struct is resilient (the framework is built for library
  evolution), so the getter returns it indirectly through `x8`; the
  replacement is three instructions of assembly.
- **`dtdeviceinfod`**: interposes `MGCopyAnswer`. Only when
  `FramebufferIdentifier` is missing and `ChromeIdentifier` is exactly
  `phone11`, it answers with Xcode's matching mask `4E5532ED-…`, retained under
  the Copy ownership rule. Existing answers and other chromes are unchanged.
  This is display metadata, not a change to the guest's hardware identity.
  On an iPhone Duo it also stands in for CoreMotion's hinge angle and device
  state managers and reports the inner display as integrated (see
  [iPhone Duo](duo-fold.md)).
- **`avconferenced`**: replaces `VCPSideCarMetal`'s two band reads and runs
  one synchronous scaler transform before the first read of each frame (see
  [Banded streams](banded-streams.md)).

Interposing works because `cryptexd`, `dtremotedisplayd`, `dtdeviceinfod` and
`CoreDeviceUtilities` are standalone images, not shared-cache ones, so dyld
binds their imports through the interposing table. `CoreDeviceUtilities` lives
on the DDI and not in the SDK, so its two symbols are weak flat-namespace
imports (`-Wl,-U`) and resolve to nothing outside `dtremotedisplayd`.
`VideoProcessing` is in the shared cache, which an interpose does not reach,
so the band reads are replaced through the Objective-C runtime.

The library ships with `system-launchdaemons-boot-environment`. An existing
guest gets it from the environment update when it next starts on a bundle
that has it.

### Conditional IOMFB dispatch

`DyldSharedCacheIOMFBForceKernPatcher` now rewrites each public swap
trampoline as:

```text
cbz   x0, <original failure>
ldr   w16, [x0, #0x14]       ; IOConnect port, zero for the capture display
cbnz  w16, _kern_Swap<Name>
b     _virt_Swap<Name>
```

`x16` is an intra-procedure-call scratch register, so the arguments reach
either implementation intact. The public, `_kern_` and `_virt_` siblings are
resolved by name; only operations with all three take part, and `SwapBegin`,
`SwapEnd` and `SwapSetLayer` must be covered. Capstone checks the trampoline
shape and the port load's operands, `ARM64Encoder` produces all four words
(`encodeCompareBranch` is new, pinned against keystone), and the 16-byte write
spans are re-attested. On 24A446 it rewrites ten entry points and leaves
`SwapSignal`, which is not a thin trampoline, on its existing path. The
`0x14` port offset was verified on 24A446 only.

### Upgrading an existing iOS 27 guest

Nothing to do by hand: bind the machine to the new bundle with its guest
environment (Launchpad's bundle switch, or `vm set-bundle <vm> <version>
--update-environment`), or run `cfw install` / `cfw update-environment`.

The patch identifier did not change, and `applyDyldPatches` normally skips an
enabled patch whose identifier is already in the guest receipt, which would
leave the old 31 four-byte sites in place for good. The undo log tells the two
implementations apart: the old one recorded 4 bytes per entry point, the new
one 16. `DyldSharedCacheUndoLog.outdatedImplementations` names that shape, and
for such a patch the installer reverts its records and applies the current
implementation in the same run. A second run finds 16-byte records and leaves
the cache alone. If the revert succeeds and the new write fails, the patch is
reported as failed and left out of the receipt rather than listed as applied.

A guest patched before the undo log existed has no records, so it cannot be
reverted this way and keeps the old bytes; it needs a restore.

**Validated (2026-10-07, `iPhone17,3 27.0.1`):** the guest was put back on the
old implementation with bundle 2.6.0 (`31 newly forced`), then bound to the new
bundle with `--update-environment`. The log shows `an earlier implementation is
applied; reverting it and applying the current one`, 31 four-byte reverts and
`10 newly forced, 0 already conditional`. A further `cfw update-environment`
did not touch the patch. After boot the VZ window scanned out and DeviceHub
showed the guest live, 30–40 ms behind the VZ window.

## Validation

- **`iPad16,1 26.6.2 (23G90)`, new test VM.** DeviceHub receives
  `supportedFeatures: 140`, `MediaStreamStart` succeeds for audio and video,
  and the view shows the live home screen, also after a cold start on the
  built bundle. SystemHook logs `inserted+devicehubfix` for `cryptexd` and
  `dtremotedisplayd`. `cryptexd` never takes the `EPERM` path on 26.x. An
  unpatched 26.6.2 iPad kept answering 0 throughout.
- **`iPhone17,3 27.0.1 (24A446)`, new test VM.** Without the hook the DDI
  never mounts. With it the hook logs `F_SETPROTECTIONCLASS EPERM, reported as
  ENOTSUP` once and the device becomes `connected` with DDI services.
  - With the old patch the stream starts but stays black (above).
  - After reverting and reapplying with the conditional dispatch, the VZ
    window still scans out, the guest encodes 41–60 fps, and DeviceHub shows
    the home screen and Settings live.
  - With the mask, DeviceHub logs `Found FramebufferMaskIdentifier from
    displayInfo` with the `phone11` UUID, and the home screen and Settings are
    clipped inside the chrome at all four corners.
  - A swipe sent to the guest moved the Settings list identically in the VZ
    window and in DeviceHub.
- **`iPhone17,3 26.6.2 (23G90)`, new test VM (2026-10-07).** Paired on its
  own, `supportedFeatures: 140`, live view 50–150 ms behind the VZ window. It
  reports `phone11` chrome without a mask too; the `dtdeviceinfod` hook fills
  it and the corners are clipped inside the chrome.
- **`iPad16,1 27.0.1 (24A446)`, new test VM (2026-10-07).** The conditional
  dispatch writes the same ten sites and the VZ window scans out normally, so
  the patch does not regress iPad. DeviceHub could not be tested: the guest
  refuses pairing (`kAMDUserDeniedPairingError`, from `devicectl manage pair`
  and from Xcode alike) without showing a trust alert. That happens before
  any of this code is involved and is left for separate work.
- **Tests.** `InjectionEnvironmentTests` covers the four targets and their
  near-miss suffixes. The seven real-cache force-kern tests (pristine 24A435
  cache via `VPHONE_DSC_PRISTINE`) cover conditional routing, the preserved
  null check, symbol discovery, dry run and idempotence, and pass. `ARM64CompareBranchTests` pins the new encoder.

Touch input sent from inside DeviceHub reaches the guest (checked by hand),
but has no automated check.
