[VirtualAudio speaker-route throws — the patch that made audiomxd survive](../virtualaudio_speaker_route_throws.md)

# The walker and its patch

## What the walker is

`VPhoneVirtIOSoundDriver`'s masquerade as `PuffinOutput` (§5 of
`virtio_sound.md`) publishes the guest's only `pspk` speaker port, which is
what makes the default route reach the virtio device at all. The price is
that VirtualAudio's speaker-route walker — the function that applies speaker
protection and the DSP chain when a property write touches the route, entered
from MediaExperience's VAD serialization listener on every launch and every
route change — meets a speaker whose protection metadata is not what a real
codec reports, and answers each surprise by killing the process:

| Site (iPadOS 26.6.2 / iOS 27) | Exception |
| --- | --- |
| 0x16ca74 / 0x172ffc | `runtime_error("No default VAD present")` |
| 0x16cf6c / 0x173580 | `runtime_error("Could not construct")` — behind the routing-mutex assertion |
| 0x16cfa8 / 0x1735bc | `runtime_error("Could not construct")` — the second one |
| 0x16d0b4 / 0x1736c4 | `runtime_error("Unexpected HAL speaker protection … *VP* speaker protection")` |
| 0x16d1d0 / — | `logic_error("Precondition failure.")` |
| 0x16d148 / 0x173828 | no exception — a direct `bl std::terminate` after the `Speaker Protection is not active on speaker route` fault log |

The five throws cross the AudioServerPlugIn C boundary, reach
`std::terminate`, and abort audiomxd; the saved serialization state replays
the same write into every launch, so one abort is a crash loop. The terminate
needs no exception at all. None of the six sites is reachable on real
hardware, where the built-in speaker is a codec this code grew up with.

## What the patch does

Every site's first instruction is replaced with a branch to the function's
own epilogue, so each fatal condition degrades to "apply nothing and
return". The diagnostic logs stay. Sites are found by shape, never by
offset:

* the walker is anchored on the `No default VAD present` string — exactly one
  adrp+add materialises the bare message (the exception constructor's x1);
  a second reference to a longer format string containing the message must
  corroborate it above the throw;
* the throw blocks are `mov w0, #<size>` + `bl ___cxa_allocate_exception` +
  a message load into x1 + a constructor call, closed by an unconditional
  branch or a `brk` (iOS 26 builds end with `bl ___cxa_throw` + branch, iOS
  27 tail-calls the throw and one block ends in `brk #1` — the scan takes
  both);
* the terminate is anchored on `Speaker Protection is not active on speaker
  route`: the fault logger's back-to-back `bl` run (the log, its releases)
  ends in the terminate, whose successor is never a call;
* the epilogue is the stack-guarded pop run after the anchor's throw (iOS
  26) or the plain frame restore (iOS 27 builds the walker without the
  protector) — shape-checked either way.

Idempotent: a re-run recognises its own branches (including the terminate
site, whose patched shape ends the `bl` run one call early) and writes
nothing. Verified against the real iPadOS 26.6.2 and iOS 27.0 binaries in
`~/.vphone/va-analysis/`: 6 sites and 5 sites respectively, byte-exact
re-runs.

## The bundle seal

`patchMachO` re-signs the Mach-O it replaces, but `VirtualAudio.plugin` is a
bundle: the outer `_CodeSignature/CodeResources` seals the directory, and a
guest with `codeSigningMonitor == 2` kills audiomxd on load when the seal
still names the old binary. The stage re-seals the bundle with
`codesign -f -s -` after the patch (`sealGuestBundle`); the same call covers
the restore-from-backup path.

## Verified in the guest

With the patch installed (`cfw update-environment`), ipad-pro-13 boots
through the serialization replay that used to be a crash loop, audiomxd
stays up, VirtualAudio initializes (`we have found the default VAD ID: 65`),
the pspk port publishes, and — reported by the user — **the boot charge
chime is audible on the Mac**. First boot may still see one audiomxd abort
before the state settles; the relaunch survives.

## The gap that followed, and the clock seed that closed it

With the walker silenced, playback still failed once the vdef's aggregate
owned the device: `HALS_IOContext_Legacy_Impl::IOWorkLoop: could not
establish a timeline after waiting 5000000 microseconds`, then
`AudioDeviceStart (err 'nope')` — the aggregate ran our device for three
seconds, never accepted its clock, and aborted the start. (The boot charge
chime had worked because it plays before the vdef takes the default device,
on a direct start.)

The cause was the plugin's zero-timestamp seed. `getZeroTimestampBlock`
advanced `(sampleTime, hostTime)` a whole period at a time but bumped the
seed only at re-anchor, so the HAL read every advancing pair as the same
frozen timestamp and never established the timeline. The seed now changes
whenever the reported pair does (`VPClockZeroTimestamp`). With that one
change, ringtone sessions play through the aggregate with no `nope`, no
timeline failure and no crash (`~/.vphone/va-analysis/clockfix.json`), and
the system route reads `PVMSetCurrentState [Audio/Video, Default, Speaker,
PuffinOutput]`.

**Corrected 2026-10-03 (night).** The seed was not the cause. AudioServerDriver
clears a device's I/O blocks at every stop, so the plugin's zero-timestamp
block existed for the first start only: the chime was that first start, the
ringtone the second. A seed that moves with every period is itself a fault —
the HAL re-anchors its timeline on each one. Both are fixed in the plugin; see
`virtio_sound.md` §6.

## Where the audio path stands after the seed fix (open work)

With the walker silenced and the clock seed advancing, ringtone sessions play
end to end **when their rate is 48000** — the vdef's aggregate then carries our
device (`AggDev 2: phys devs {PuffinOutput}`) and the Mac plays it; the boot
charge chime, a direct 48k start, was audible to the user. Two further facts,
both from `~/.vphone/va-analysis/vol4.json`:

1. **44100 sessions exclude the device.** A RingtonePreview session runs its
   AudioQueue at 44100; the vdef then builds its aggregate around the
   **Null_Device** (`AggDev 8, sr: 44100`) because our device advertises
   `samplingRates = @[@(48000)]` only, and the preview is silent. A dual-rate
   build (advertise 44100, resample in `writeMixBlock`, rate-aware clock) was
   written and built but not yet validated: the volume-control experiment it
   shipped with (below) removed the boot chime, so the plugin was rolled back
   to the last confirmed-audible state (the seed fix alone) pending a clean
   test. The dual-rate and resampler code exists in the session notes, not in
   the tree.
2. **The pspk route runs in HardwareOnly volume mode.** VirtualAudio fails
   `OutputVolumeControl_HAL_Common.cpp:1390 "Volume Mode is HardwareOnly but
   physical device does not support HW volume"` and every volume set on the
   vdef errors. Adding `ASDLevelControl`/`ASDBooleanControl` (the macOS
   AppleVirtIOSound plugin's own volume API, confirmed present in the iOS
   AudioServerDriver framework) is the right shape — but the first attempt
   also broke the boot chime, so it needs re-introducing on its own, with the
   element/scope choices checked against what the pspk volume queries expect.
