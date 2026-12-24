[VirtualAudio speaker-route throws — the patch that made audiomxd survive](../virtualaudio_speaker_route_throws.md)

# The mute dispatch

## Handoff state (2026-10-03, session 3 — the mute dispatch)

**Machine**: ipad-pro-13 on the v5 build (controls via explicit-class
initializers, everything else as before); VirtualAudio carries the 6-site
`speaker_route_throws` patch; `ProductIDOverride=198` and
`VPhoneVirtIOSoundDeviceUID=PuffinOutput` prefs set. audiomxd stable, no
crashes. **The boot charge chime is still silent** — the regression this
session chased to ground.

**Regression history (fix 1 of the previous handoff, in three acts):**

1. *Factory initializers are poison on the guest ASD.* The
   `muteControlWithValue:…` / `volumeControlWithDecibelValue:…` factories are
   state-dependent: runs where they returned real controls still failed the
   route unmute with 'what', and later runs returned the raw FourCharCode
   `'togl'` (0x746f676c) as an `id`, which release-faulted in the caller's
   epilogue and crash-looped audiomxd (`audiomxd-*.ips`). The explicit-class
   initializers — `initWithValue:isSettable:forElement:inScope:withPlugin:
   andObjectClassID:` and the decibel twin — construct deterministically;
   a guest-side reflection probe confirmed both return real ASD controls
   that register under exactly the class ID passed ('mute' 0x6d757465,
   'vlme', 'dsrc' — read back through `objectClass` and
   `isKindOfAudioClass:` in v5's init log). v4 (this construction) is the
   first controls build audiomxd survives cleanly: runs=1, pspk port
   published, endpoint typed Speaker, volume range answers.
2. *Controls registering correctly is still not enough.* v5 proved the
   registration and still: `selector "mute"` fails 'what' at (outp, 0),
   ProcessRoute throws its CAException, the aggregate lands on Null_Device,
   no `PVMSetCurrentState`, no chime.
3. *Root cause, by disassembly.* AudioServerDriver's resident `__TEXT`
   (535968 bytes) was paged out of a guest process that dlopens it
   (`asdtext-guest.m`), turned into a self-contained MH_OBJECT host-side
   (`patch-macho.c`: `__TEXT` fileoff→0, vmaddrs rebased by the same delta,
   header trimmed to the one segment), and disassembled with
   `llvm-objdump` (`asd.dis`, 104362 lines) after a guest reflection probe
   (`asdimp-guest.m`) reported the PAC-masked IMP offsets of every method of
   interest relative to `dli_fbase`. Finding: the FourCharCode `'mute'`
   occurs in exactly two comparisons in the whole image (0x3b8f0, 0x3bc10),
   both inside ASDBooleanControl's control-level code; ASDAudioDevice's
   device-level dispatch — the binary-search selector trees behind its
   `hasProperty:` (0x3528) / `getProperty:` (0x1cf4) — has no 'mute' case
   at all. (Eight other `#0x6d75` materializations are `'muid'`, ModelUID —
   low half 0x6964.) macOS's ASD dispatches device-level mute; iOS's
   doesn't, so no plugin device can inherit it, and VirtualAudio's
   Device_HAL_Common unmute-then-read-back on the device object gets 'what'.

**v6 fix (built this session, install pending): `VPVirtIOSoundDevice` answers
device-level mute itself.** The ASD property plumbing the driver's C ops call
into is declared on ASDObject in our header and overridden on the device:
`hasProperty:`, `isPropertySettable:`,
`dataSizeForProperty:withQualifierSize:andQualifierData:`,
`getProperty:withQualifierSize:qualifierData:dataSize:andData:forClient:`,
`setProperty:…` (signatures from the arm64e argument layout of
ASDAudioDevice's own implementations: x2 = address, x3/x4 = qualifier,
x5 = in/out `UInt32 *dataSize`, x6 = data, x7 = client). A
`VPIsDeviceMuteAddress` predicate (selector 'mute' — the iPhoneOS SDK headers
omit `kAudioDevicePropertyMute`, so it is `0x6d757465` beside the 'ispk'
constant — scope glob or outp, element 0/main) routes to a shadow
`UInt32 _muteState`; sets forward to the registered `ASDBooleanControl`
through `setValue:` only — `booleanValue` does not exist on the class (the
getter is `value`), and calling it would be an unrecognized selector inside
audiomxd. Everything else passes to `super`.

**Verification for v6 — run, and the override did not change the outcome.**
v6 deployed (guest plugin sha byte-identical to the build), audiomxd stable,
device 37 `PuffinOutput` activates — but `Device_HAL_Common.mm:290 Set mute
value of 0 … (selector kAudioDevicePropertyMute; 'outp'; 0)` still fails
`'what'` (:307), `RoutingManager.cpp:3515 CAException … ProcessRoute: 'what'`
still throws, and the aggregate is still built `master = "Null_Device"`. Two
new facts from the same capture (`v6-restart3.json`, pid-filtered — note
vphoned's `logs.syslog` `process` filter silently drops the plugin's
`com.vphone.audio` lines; only the unfiltered query returns them, and its
4000-line default truncates mid-restart, so use unfiltered + `max_lines`
5000):

1. The rejection is server-side and logged:
   `HALS_UCPlugIn.cpp:1190 HALS_UCPlugIn::ObjectSetPropertyData: failed:
   [<private>/<private>/0], Error: 2003329396` — the HAL *server's*
   plugin-bridge rejects the device-level mute before (or while) consulting
   the driver ops.
2. Immediately after, the **control** path succeeds:
   `HALS_PlugInControl::SetPropertyData: control id 40, property address
   ['bcvl', 'glob', 0], owning device UID PuffinOutput, control type external
   driver, control scope 'outp', control element 0, mute: 0.000000`. The
   server knows our ASDBooleanControl is a mute control (it labels the value
   "mute:"), sets its 'bcvl' fine — only the device-level selector dies.

So the open question is whether the driver ops ever reach the overridden ObjC
methods for a device-level selector. The follow-up build (in flight) adds
`prop-probe` logging: the first 40 `hasProperty:` selectors seen, a log on
every mute-address hit in each of the five overrides, and an init-time
`class_getInstanceMethod` presence check. Outcomes and what they mean:

* probes fire with 'mute' → the 'what' is generated above the driver (HALS
  pre-validation); the plugin cannot fix it from ObjC, and the fix moves to
  patching VirtualAudio's mute handling (a new site in the existing
  `speaker_route_throws` patch family).
* probes fire but 'mute' never arrives → same conclusion: the server never
  forwards the selector.
* no probes at all → the ASD C-op layer answers device-level properties
  without calling these ObjC methods; the subclass-override approach is
  wrong on iOS and the candidate becomes swizzling ASDAudioDevice's methods
  at plugin init (before any device registers) or the VirtualAudio patch.

Guest probe leftovers to sweep: `/var/mobile/asdimp*`, `asdtext*`,
`asd-text.bin`.

Probe-infrastructure notes for whoever extends this: vphoned's
`files.read` with `binary:true` truncates at 524288 bytes (the needed
functions all sit below 0x80000); `processes.kill` refuses without
`{"pid":N,"force":true}`; an unentitled launchd daemon sees zero HAL
devices, so client-side probing is a dead end — the reflection/memory-dump
probe running *inside* a process that has the framework loaded is the
working shape. Artifacts in `/tmp/va-analysis/` (asd-patched.bin, asd.dis,
the three probe sources, patch-macho.c) and captures `v4-restart2.json`,
`v5-restart.json`.

## The probe settled it: the server never forwards 'mute' (2026-10-03, session 4)

The probe build (v6+probe) appended a `VPProbeLog` sink to
`/var/mobile/vpprobe.log` — vphoned's syslog capture is a live tail that
swallows early-restart lines and its `process` filter drops the plugin's
subsystem outright, so a file was the only reliable channel. The result
(`probe.b64`, pulled before the sweep): **60 `hasProperty:` calls reached the
override, not one of them 'mute'** — the overrides dispatch for every other
selector, so the third outcome above is ruled out and the first is the
answer: `HALS_UCPlugIn.cpp:1190` pre-validates the device-level set against
the plugin's driver-op table, finds no 'mute' entry, and answers 'what'
(2003329396) without ever consulting the driver. No plugin-side fix exists on
iOS; the fix is the VirtualAudio binary below. The overrides stay in the
plugin as macOS-parity dispatch (the doc comment in
`VPVirtIOSoundPlugin.m` says so); the probe sink itself is gone.

## `system-virtualaudio-cfw-mute_set_throw` — the mute-set throw

With the 'what' unavoidable, the remaining lever is what VirtualAudio does
with it. `Device_HAL_Common`'s set wrapper logs FAIL (`:307`) and EXCEPTION
(`:308`) then **throws `CAException("Unable to set property data.")`** out of
the property callback; `RoutingManager.cpp:3515` catches it and abandons the
route — the aggregate's master stays `Null_Device`, no
`PVMSetCurrentState`, no chime. Every caller of the wrapper ignores its
return value, so turning the throw into a quiet return through the wrapper's
epilogue is safe: the diagnostics still log, the route proceeds as if the
mute had held (and the control-level 'bcvl' set the server already performed
stands).

The patch (`patchMuteSet` in the same `CustomFirmwareVirtualAudio.swift`,
verb `cfw patch-virtualaudio-mute`, both install paths riding one
`patchMachO` call with `patch-virtualaudio` — staging restarts from the
pristine `.bak`, so two calls would not compose):

* **Anchor**: the log format `Set mute value of %u on HAL device`
  (stable prefix across both builds), found as a cstring in a real string
  section and referenced by exactly one adrp+add in `__text` — inside the
  wrapper's selector dispatch. The wrapper is the enclosing
  pacibsp-to-pacibsp function.
* **Site**: within the wrapper, the CAException throw block. A CAException
  carries no message string, so the walker patch's `isThrowBlock` shape
  (x1 message load + constructor call) does not match it; the CAException
  shape is: the `___cxa_allocate_exception` call, then `str xN, [x0]`
  (vtable) and `str wN, [x0, #imm]` (status) stored into the allocated
  object, then a call after the store (`___cxa_throw`), closed by the `brk`
  the compiler plants after a call it knows never returns. On both builds
  that block is **17 instructions from the allocation call to the `brk`** —
  the scan budget (`isCAExceptionThrowBlock`) is 32 for exactly this reason;
  16 (the runtime_error budget) exits one instruction before the terminator
  and reports the block absent.
* **Discriminator**: iOS 27's wrapper holds a *second* CAException — the
  deactivated-device throw (`'!obj'`, log "Device has been deactivated.").
  What tells them apart is the EXCEPTION log window: the target throw has an
  adrp+add forming a cstring **containing** `Unable to set property data.`
  within 0x40 bytes above the site (the actual gap is 7 instructions on both
  builds); the deactivated throw's window references its own string. On
  26.6.2 the deactivated throw does not exist, and exactly one candidate
  survives on each build.
* **Epilogue**: the wrapper's single `retab`, walked back to its entry by the
  same guarded-canary chain logic as the walker patch (`epilogueEntry` is
  shared) — except the retab cannot be searched forwards from the throw,
  because the mute-set throw sits *below* the epilogue (the wrapper's
  success path returns before the failure paths); it is enumerated within the
  function's own bounds instead.
* **Write**: `ARM64Encoder.encodeB` from the throw site (the `mov w0, #0x10`
  sizing the exception) to the epilogue entry. Backwards branches, −0x558
  (26.6.2) and −0x32c (iOS 27).

Verified against the real binaries (`/tmp/va-analysis/mute-verify/`):
exactly one site and one epilogue each (26.6.2: throw 0xee224 → epilogue
0xedfcc, wrapper 0xeda04–0xee2e4; iOS 27: throw 0x111ac8 → 0x11179c,
wrapper 0x111168–0x111b8c), dry-run writes nothing, second apply is
byte-identical (`cmp`), and both verbs compose on one copy (`patch-virtualaudio`
then `patch-virtualaudio-mute`, re-run idempotent).

**iOS 27.2 (2026-11-05, iPhone19,4 24B91020).** The site was not found
("expected exactly 1 mute-set throw in the wrapper at 0x103ce0, found 0"),
and because the five VirtualAudio patches share one staged copy, all five
were left off. 27.2's set wrapper throws a `std::system_error` instead:
`mov w0, #0x20`, `___cxa_allocate_exception`, `mov x20, x0`, `mov x1, x21`,
a constructor call on the object (`bl 0x1ee9c4`, x0 still the object), the
typeinfo and `std::system_error`'s destructor, `mov x0, x20`,
`___cxa_throw`, `brk`. Nothing is stored into the object, so the CAException
shape refused it. The deactivated-device throw has the same new shape and is
still told apart by the log window. The block check now also takes an
object built by a call made while x0 still holds it (a constructor); a call
after x0 was overwritten does not count. On 27.2 it finds exactly one site,
throw 0x10462c → epilogue 0x104314 (wrapper 0x103ce0–0x104738); a second
apply reports the branch already there and leaves the file identical. The
other four sites matched 27.2 unchanged. With all five applied, Safari
played a stream through the virtio sound plugin (29 s, 1 280 064 frames in,
0 bytes dropped).

The mute-set wrapper is a different function from the walker: the two
patches are siblings over the same binary, not one site list — the walker's
six sites (table above) all live in the speaker-protection walk, the
mute-set throw in Device_HAL_Common's set wrapper, reached after them on the
same route establishment.
