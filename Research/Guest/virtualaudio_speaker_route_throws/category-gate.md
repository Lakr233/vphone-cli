[VirtualAudio speaker-route throws — the patch that made audiomxd survive](../virtualaudio_speaker_route_throws.md)

# The gate is the category: RingtonePreview drops the device from discovery (2026-10-03, session 5)

The v7 build (dual-rate stream, speaker controls, device-level mute/nsrt
dispatch) is audible for one flow and silent for another, and the difference
is not the device, the rate, or the mute/nsrt noise — it is the **audio
category** the session runs under.

**The failing flow** (tone tap in Settings ▸ Ringtone; captures
`nr1-tone2.json`, `nr2-tone.json` in `/tmp/va-analysis/`):

1. mediaserverd logs the session going active, `[NonMixable]`, with
   category **'crnp'** (RingtonePreview) in the Parsed RouteConfiguration.
2. Within a second every discovery client *removes* the device:
   `Output devices changed - PuffinOutput` from chronod, duetexpertd,
   SpringBoard and mediaremoted (each tagged `(Audio - Disabled)`).
3. The Audio discoverer answers `no available routes for clientName=…,
   discovererType=Audio`.
4. mediaplaybackd fails `Get SelectableOutputs` three times, then
   `itemfig_createRenderTriplesForAudio: No audio device is available` —
   no render pipeline, silence.
5. On session end (`going inactive` / `stopping playing`),
   `Output devices changed + PuffinOutput` — the device returns.

**The working flow** (`stut1.json`, WebKit mp3 in Safari): the session is
`[MediaPlayback/Default] [NonMixable] [System Music]` — category **'csav'**
— and the same discoverer line reads `Available routes for
clientName=mediaremoted, discovererType=Audio: [0].扬声器`; no
SelectableOutputs failures; StartIO runs and the Mac plays it. (stut1's
StartIO was this WebKit session — that capture never proved a ringtone
worked.) A real iPhone (`iphone-live.json`) also logs transient no-routes
discoverer lines but never removes a device and never fails
SelectableOutputs.

The route pick itself succeeds even in the failing flow
(`FigRoutingManagerCopySelectedBufferedEndpoint: pickedEndpointName=扬声器 …
routingContextType= System Audio`). What fails is the route-configuration
computation for the RingtonePreview category, and its failure mode is to
retract the pspk port from discovery wholesale.

**Hypotheses killed this session:**

* *'noct' GET errors* (`HALS_AHPPlugIn.cpp:119`, error 1852793716 =
  `kVirtualAudioObjectRoutingNotSupportedError`). The literal source string
  is VirtualAudio's `"Routing is not supported: attempt to activate the
  routes failed."` — and the same errors appear in the **working** stut1
  capture. Tolerated noise, as are the nsrt/mute 'what' failures (which did
  not even recur in these captures).
* *Boot-time nominal rate.* A verified 44100-nominal boot (see below) fails
  the tone tap identically to the 48000 boot. The `Device Hints vdef nsrt
  44100` lines during sessions come from VirtualAudio's negotiation cache,
  not the boot preference. The dual-rate device code stays — a 44100
  aggregate needs it — but it is not the gate.

**Where the ringtone route diverges in the binary** (26.6.2): the
route-subtype family `_speaker_ringtone` (beside `_speaker_general`,
`_speaker_movie`, `_speaker_alarm`, `_speaker_latenight_*`), a subtype
named "Local System Sound For Ringtone Category", a routing database whose
misses log `Category %s does not exist in the database`, and the
`kVirtualAudioPlugInPropertyActiveNonQuiesceablePortsForCategory` /
`…ForRouteConfiguration` property sites — the plugin-side exception sources
for 'noct' / `kVirtualAudioObjectCategoryNotSupportedError` / 'unspec'.
None of the route-activation failure strings appear in any capture, so the
failing branch logs nothing we currently match.

**cfprefsd clobbers direct plist writes.** Writing
`/var/mobile/Library/Preferences/com.apple.coreaudio.plist` through
`files.write` gets rewritten by cfprefsd as a bplist that drops both
`VPhoneVirtIOSound*` keys (the device then boots as `VPhoneVirtIOSound:0`,
the default UID, and nothing routes). The durable write is the
`settings.set` RPC
(`{"domain":"com.apple.coreaudio","key":…,"value":…,"type":"float"|"string"}`),
which goes through CFPreferences.

**The abort signature (found across every failing capture):** the 'crnp'
route-change handler does not complete. It logs

```
VirtualAudio_PlugIn.mm:4270  Parsed RouteConfiguration: [ [ Category: 'crnp'; Mode: 'imdf' ]; … ]
VirtualAudio_PlugIn.mm:2766  The routing mutex was left held after handling a route change. Unlocked it.
HALS_AHPPlugIn.cpp:126       ObjectSetPropertyData: got an error from the plug-in routine, Error: 1852793716 ('noct')
```

in immediate succession — the handler bails between parsing the
configuration and finishing (an exception unwinds past the unlock; the
watchdog at :2766 catches it), and the property **SET** that drove the
route change fails `'noct'` ("attempt to activate the routes failed",
`kVirtualAudioObjectRoutingNotSupportedError`) on the now-inconsistent
state. Line **126** is the SET path; the `:119` GET errors seen in
*working* captures are a different, tolerated site. Cross-capture
provenance (all captures in `/tmp/va-analysis/`):

| Capture | Flow | :2766 mutex-left-held | :126 SET error | Session outcome |
| --- | --- | --- | --- | --- |
| nr1-tone2 | RingtonePreview 'crnp' | **4×** (idx 302/684/774/901) | **4× 'noct'** right after each | silent (session retried 4×) |
| nr2-tone | RingtonePreview 'crnp' | 1× | 'noct' | silent |
| v8-ring | RingtonePreview 'crnp' (2026-10-03, current guest) | 1× (idx 3501) | 'noct' (idx 3502) | silent |
| stut1 | WebKit 'csav' (working) | **0** | 1× — but error **2003329396 ('what')**, plus 10× :119 GET 'noct' | audible |
| iphone-live | real iPhone, ringtone + playback | 0 | 0 | audible |

So the divergence is exactly two lines: the 'crnp' computation dies inside
the handler, leaves the mutex behind, and the SET fails 'noct'; the 'csav'
computation never aborts. CoreMedia reads that failure as "no available
routes" and discovery drops the device (the `- PuffinOutput` cascade
above). The 'what' SET failure in the working capture is the familiar
mute/nsrt rejection — tolerated.

**Deploy note (same session):** the v8 build installed as `2.3.2-local`
(the bundle version bumped), but the deploy chain ran `bundle accept
2.3.1-local` — accept marks trust, **`bundle use <version>` is what
activates** — so the guest kept booting the old plugin (zero
`com.vphone` lines in the captures; the signature above reproduced on v7).
Activation fix: `bundle use 2.3.2-local` → `cfw update-environment` →
`vm start`. Symptom to check first in any future capture: the plugin's
boot line (`device PuffinOutput: … Hz nominal`) must appear before
trusting the rest.

**The v9 selector inventory (file sink) — and what it rules out (2026-10-03,
afternoon).** Two infrastructure facts first:

* The 2.3.x guest bundles' `vphoned` syslog tail **no longer delivers
  `com.vphone.audio` lines at all** — under the 2.2.5-era bundle they flowed
  (seven boot lines per audiomxd restart, plus session-time rate-probes);
  with 2.3.x they are absent from every capture, unfiltered query included,
  while the plugin binary in the guest is byte-identical to the build. The
  inventory therefore also lands in `/var/mobile/vpquery.log` (v9:
  `VPLogToFile` in `VPVirtIOSoundPlugin.m`, UTC-stamped, 4 MB cap,
  `=== plugin load ===` segment marker — the channel the session-4
  reflection probe already proved writable). Pull it with `files.read
  binary:true`.
* `logs.syslog` returns the last `max_lines` **buffered** lines and returns
  early once it has them — on a guest flooded by mDNSResponder noise
  (≈5000 lines/s) a capture started before the event it wants closes within
  a second or two and misses it entirely. Drain first (`seconds:1,
  max_lines:5000`), then start the real window.

The inventory's verdict: **during the failing 'crnp' attempts the plugin's
objects are asked nothing new at all.** The full init vocabulary (~40
tuples: `clas uid stm# pfta ctrl siso nsrt ring saft ltnc clok cstb tran
schn pft term clkd accs hidn exsm box# clk# drte dflt sflt auto muid lnam
aerE cfsz sact evAd evAS dsHS dsOr srnd …`) is asked in the first second
after respawn; the only flow-time additions in both the ring and Safari
legs are `size nsrt` → `set nsrt 44100` (the device-level rate set works —
it reaches the override, answers YES, `setSamplingRate` runs) — and then
the ring leg goes silent while the handler aborts. The divergence is
entirely inside VirtualAudio; no missing plugin property is involved.

**The abort site, found statically.** The route-change handler is
`0xa203c–0xa46dc` in the 26.6.2 plugin (anchored by the
`Parsed RouteConfiguration` string at `0xa2bc8`; the mutex watchdog that
logs "was left held … Unlocked it." is at `0x3a2720`). The handler builds a
`std::map<UInt32, …>` from its argument's VAD list (entries with flag
`+0x131 == 1`, key = the FourCC at `+0x20`), then walks the parsed
configuration's session list and does `map::at(sessionCategory)` with the
category FourCC from `+0x60` — the descent loops at `0xa238c`/`0xa23a8`
fall through to the throw at `0xa3e7c`, which loads
`"map::at:  key not found"` into a noreturn throw helper. A libc++
`logic_error` has no VirtualAudio EXCEPTION template, which is exactly why
the captures show no exception line: **the RingtonePreview category has no
entry in the category→VAD map, `map::at` throws, the handler unwinds past
the routing-mutex unlock, the watchdog at :2766 catches it, and the driving
property SET fails 'noct'.** The handler holds nine throw blocks in all
(`map::at` at `0xa3e7c`, `runtime_error("Could not convert")` at
`0xa3e8c`, five `logic_error("Precondition failure.")`/`"Could not
construct"` pairs at `0xa3f6c`–`0xa419c`, and a merged
construct/find/convert block at `0xa4230`–`0xa42cc`).

The map's population comes from the routing settings for the effective
ProductID — `ProductIDOverride=198` is a simulator class whose route set
evidently lacks the RingtonePreview entry, while 'csav' is present. The
ActuatorSettingsFactory gate (`0x36d4f0`) accepts ProductIDs
{146–169, a bitmask set ≤ 46, 197, 198, 4013–4018, 8010–8025}; only
195/196 force the "input processing disabled" path, so 197 / 4013–4018 /
8010–8025 are untried real-path candidates (a live matrix is in flight).

**Disassembly convenience for whoever continues here:** `otool -tV`
annotates string references inline — `add x3, x3, #0x5d5 ; literal pool
for: "…"` — so anchor hunts in this binary are greps over the annotation
text (`/tmp/va-analysis/va.dis`), not adrp+add address math.
**Layer 2 — the SpeakerProtection chain throw (2026-10-03, decoded).** With
`ProductIDOverride=8010` — the only accepted ProductID whose category→VAD map
covers `'crnp'` — the ringtone route change runs its full pipeline (route
list built, aggregate master `PuffinOutput`) and dies building the route's
DSP chain. `graph_configurations.plist`, loaded from
`/Library/Audio/Tunings/<acoustic ID>/VAD/` (`AID2029` on the iPad Pro 13;
the loader at 0x2fb36c joins the CommonData tuning path with `VAD` and the
filename — a filename literal referenced at 13 code sites), gives every
`speaker_*` configuration `chainType "clhs"`. The DSP chain factory (F2,
0x117628) switches on that fourCC: `clhs` (b.eq at 0x117ac8) takes the HAL
SpeakerProtection branch 0x117c30, whose config constructor (0x3dcccc, a
0xd0-byte object, exactly two callers) first calls `findDevice("Speaker")`
(0x3dc460: registry singleton → find → `LockWeakPtrOrThrow` at 0x3dc4a8,
line 60) — and a VM's device registry has no physical Speaker, so it throws
`Could not lock weak ptr (:60)`. The chain is destroyed, RoutingManager.cpp:1774
logs `Failed to activate a route list`, the route change fails `nort`
(1852797556), and the guest stays silent with no fallback. PID matrix
rounds 1–2: 197/4013–4018/8011–8020 all abort at layer 1 (`map::at` on
`'crnp'`); 195/196 die at VirtualAudio init (timeout, degenerate); only 8010
reaches layer 2. The mute `'what'` failure is benign (server-side
pre-validation).

**Why the fix is a plist, not a binary patch.** `dflt` — the chainType every
`beam_mic_*`/`omni_mic_*` configuration already ships — takes the generic
graph chain instead (0x117a38: 0x4c0 object, F1 ctor 0x117088, no
`findDevice`, wraps a shared control block). Every speaker configuration's
`graph`/`austrip` tuning files exist in the same VAD directory, so flipping
`chainType` alone moves the speaker routes onto the proven mic path. The
plist sits on the sealed system volume, so runtime `files.write` fails
EROFS; the change ships as `system-virtualaudio-cfw-speaker_graph_chains`
(see `Research/0_binary_patch_comparison.md`), which stages the plist
offline like `patch-build-version` does. Null-tolerant `findDevice` patches
are structurally dead: `buildParams` (0x3dc518) dereferences the returned
`Device*` at its first virtual call (0x3dc550), reached from both
0x3dcda4 (config ctor) and 0x1182a4 (F2's reconfigure) — a null return
crashes instead of degrading; the `LockWeakPtrOrThrow` helper 0x53a08 has
40+ callers; skipping `buildParams` leaves an uninitialized output map the
destructor crashes on. Candidate D (NOP the `clhs` b.eq at 0x117ac8 so the
factory returns a null chain via the Unsupported path) stays as the
fallback if the plist route fails empirically — downstream null-chain
tolerance is unverified.

**Empirical validation (2026-10-03, iPad Pro 13 / 26.6.2).** The plist
route works; Candidate D stays retired. With the patch applied through
`cfw update-environment` (all 8 `speaker_*` chains `clhs` → `dflt` in
`AID2029/VAD/graph_configurations.plist`) and `ProductIDOverride=8010`
persisted in `com.apple.audio.virtualaudio`, a Ringtone-preview tap on a
pristine boot — no manual audiomxd restart — shows the complete chain in
syslog: `AggregateDeviceUtilities` builds the VAD with `master =
PuffinOutput`, the generic `dflt` graph chains are created, and
`HALS_IOEngine2::_StartIO … State: Running` follows
`cmsSetIsPlaying … [RingtonePreview/Default] [System Audio] starting
playing to output VAD`. All four abort signatures are absent:
`map::at` 0, `Could not lock weak ptr` 0, `mutex was left held` 0,
`DSPGraphChain_HAL_SpeakerProtection` 0. Re-running the environment
update is idempotent (`8 speaker chains already 'dflt'`, no write).
One reading in that capture was later corrected — see the next
paragraph: the StartIO evidence was checked against the wrong device
identity.

The `:223` residue is **fatal**, not benign — the "non-fatal" reading
above was a false positive, corrected 2026-10-03 when the user reported
complete silence with the volume dead. The StartIO "Running" lines sat
on `Null_Device (VAD [vdef] AggDev 8)`, not the PuffinOutput aggregate
the audible era starts (`stut1.json`: `StartIOProcID: 78 PuffinOutput
(VAD [vdef] AggDev 2)`). Device identity, not the Running state, is the
evidence that matters: the decline at
`RoutingHandler_Playback_GenericConfig1.cpp:223` — "HAL Speaker
Protection is missing. Failing route", on the `Category: 'crnp'`
reconfiguration — drops the vdef's output stream onto Null_Device, every
"playing" signature is genuine, and nothing is audible. The capability
query the handler gates on never leaves VirtualAudio (0 hits in the ASD
plugin's file logs), so no plugin can supply it; the fix is the third
binary patch, `system-virtualaudio-cfw-speaker_protection_gate` (see
`Research/0_binary_patch_comparison.md`), which rewrites the decline's
own log block into a branch back to the gate's fall-through. The `nort`
failures from `VirtualAudio_PlugIn.mm:2815` remain, four per tap, and
are expected to be benign once the route survives.

A deployment hazard worth knowing: the first environment update after a
`bundle install-local` ran while the store swap was still settling, so
the helper exec'd the pre-swap binary against post-swap resources and
the plist step silently never ran (that build had no plist call site).
Symptom: every other guest change landed, Tunings untouched. Rule:
never run `install-local` concurrently with a helper-driven CFW
operation; re-run the environment update after the store settles.
