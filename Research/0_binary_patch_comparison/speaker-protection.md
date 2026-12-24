[Patch comparison](../0_binary_patch_comparison.md)

# VirtualAudio speaker protection

## VirtualAudio's SpeakerProtection chain — the speaker route's last blocker (2026-10-03)

`system-virtualaudio-cfw-speaker_graph_chains` (new), *not* a binary patch:
it rewrites the tuning set's `graph_configurations.plist` on the guest system
volume (`/Library/Audio/Tunings/<acoustic ID>/VAD/`, e.g. `AID2029` for an
iPad Pro 13; the ID varies by board, so `cfw install` and
`cfw update-environment` walk the `Tunings` directory instead of naming one).
Verb `cfw patch-virtualaudio-graph-configurations` on a staged copy, format
preserved (binary in, binary out), idempotent. An image with no tuning sets —
iOS 27's VirtualAudio carries no `graph_configurations.plist` reference at
all — is skipped quietly. Patcher:
`FirmwarePatcher/CustomFirmware/CustomFirmwareVirtualAudioGraphConfigurations.swift`.

**Fault.** With the walker and mute-set throws quieted and
`ProductIDOverride=8010` (the only accepted ProductID whose VAD map covers
`'crnp'`, the RingtonePreview category), the ringtone route change runs its
full pipeline — route list built, aggregate master `PuffinOutput` — and then
dies building the route's DSP chain. `graph_configurations.plist` gives every
`speaker_*` configuration `chainType "clhs"`, and the DSP chain factory
(0x117628, iPadOS 26.6.2) switches on it: `clhs` builds the HAL
SpeakerProtection chain, whose config constructor (0x3dcccc) calls
`findDevice("Speaker")` (0x3dc460) → registry lookup →
`LockWeakPtrOrThrow` throws `Could not lock weak ptr (:60)` — a VM's device
registry has no physical Speaker. The chain is destroyed,
`RoutingManager.cpp:1774` logs `Failed to activate a route list`, the route
change fails `nort` (1852797556), and the guest stays silent with no
fallback. `dflt` — the chainType every `beam_mic_*`/`omni_mic_*`
configuration already ships — takes the generic graph chain instead: no
device lookup, the configuration's `graph` DSP file (which the tuning set
ships for every speaker configuration) is loaded directly. The patch flips
every `speaker_*` entry's `chainType` from `clhs` to `dflt` and touches
nothing else. Static analysis ruled out every null-tolerant patch of
`findDevice` itself: `buildParams` (0x3dc518) dereferences the returned
`Device*` immediately at two call sites (0x3dcda4, 0x1182a4), so a null
return would crash instead of degrade. Research detail:
`Research/Guest/virtualaudio_speaker_route_throws.md`.

## VirtualAudio's speaker-protection gate — the decline after the build (2026-10-03)

`system-virtualaudio-cfw-speaker_protection_gate` (new), same
`VirtualAudio.plugin` binary, verb `cfw patch-virtualaudio-sp-gate`, riding
the same `patchMachO` staged copy as the other two VirtualAudio verbs
(`patch-virtualaudio`, `patch-virtualaudio-mute`) in both `cfw install` and
`cfw update-environment`. Patcher:
`FirmwarePatcher/CustomFirmware/ExecutablePatches/VirtualAudio/CustomFirmwareVirtualAudio.swift`.

**Fault.** With layers 1–3a quieted (walker throws, mute-set throw, plist
chains), the ringtone route change still declines at its last step:
`RoutingHandler_Playback_GenericConfig1.cpp:223` — "HAL Speaker Protection is
missing. Failing route %s" — because the route's device list calls for HAL
Speaker Protection, a capability only a physical codec reports. The route is
*finished* when the decline lands: virtual stream on `pspk` at the matched
rate, the `dflt` DSP chain built, IOProc cache warm. The capability query
never leaves VirtualAudio — the ASD plugin's file logs show 0 'caps'
selectors reaching it — so no plugin-side fix exists. The handler's failure
path puts the vdef's output stream on `Null_Device`: a StartIO "Running"
signature still appears (on `Null_Device`, `VAD [vdef] AggDev 8`), which is
how an earlier validation was fooled; the audible era's signature is StartIO
on the `PuffinOutput` aggregate (`AggDev 2`). The guest is completely silent
and the volume is dead.

**Reveal** (all Capstone-decoded, no literal address): anchored on the
cstring containing `HAL Speaker Protection is missing. Failing route` — a
format three routing handlers share — and discriminated by requiring the
enclosing pacibsp-to-pacibsp function to also reference
`RoutingHandler_Playback_GenericConfig1.cpp`. Within that one handler, the
gate is the branch whose forward target heads the log block: a target at or
above which, within 0x100, the format's adrp+add sits, and the file name's
adrp+add too (both builds hold them 0x34 apart, 0x84 above the block's
entry), and whose target opens the os_log allocation itself (`mov w0,
#<size>` followed by the allocation call). That last shape check is what
kills the near miss: iOS 27 holds a `cbz x0, 0x146360` whose target lands
0xC4 below the format ref, inside the string window but on a `sub`, not a
block head. The scan decodes each word rather than trusting Capstone's jump
group — the gate is a `tbz` (`tbz w21, #0` on 26.6.2, `tbz w19, #0` on
iOS 27), which the group tagging misses — through
`decodeConditionalBranchTarget`, which reads the 19-bit immediates of
`b.cond`/`cbz`/`cbnz` and the 14-bit one of `tbz`/`tbnz`, sign-extended.

**The write.** The gate's branch is left untouched — that is what lets the
anchor resolve the site again on an already-patched binary. What changes is
the log block's own entry: the `mov w0, #0x14` opening the os_log becomes a
`b` back to the gate's fall-through, so a taken gate lands directly on the
success continuation the handler already built. Verified on both builds
that the fall-through never re-reads the register the gate tested (w21 /
w19), so no stale verdict flows on. The block is entered only by the gate's
jump — the instruction above the head is an unconditional branch on both
builds (`b 0x136d28` at 0x136874; `b 0x1467a0` at 0x14639c), checked before
anything is written, so rewriting the head orphans no fall-through.
Idempotency is exact, not marker-based: a re-run finds the head holding an
unconditional branch, decodes it, and requires its target to be the gate
site's own successor — a shape no compiler emits — before reporting
already-patched; a foreign branch at the head is an error, never
overwritten. Verified on the real iPadOS 26.6.2 and iOS 27 binaries: the
expected sites on both (gate 0x136620 → head 0x136878, fall-through
0x136624; gate 0x1460b4 → head 0x1463a0, fall-through 0x1460b8), writes
byte-identical on re-run, and all three VirtualAudio verbs composing on one
staged copy with a clean second pass. Research detail:
`Research/Guest/virtualaudio_speaker_route_throws.md`.

## VirtualAudio's volume-mode precondition — the decline after the gate (2026-10-03)

`system-virtualaudio-cfw-volume_mode_precondition` (new), same
`VirtualAudio.plugin` binary, verb `cfw patch-virtualaudio-volume-gate`,
riding the same `patchMachO` staged copy as the other three VirtualAudio
verbs in both `cfw install` and `cfw update-environment`. Patcher:
`FirmwarePatcher/CustomFirmware/ExecutablePatches/VirtualAudio/CustomFirmwareVirtualAudio.swift`
(the handler is resolved once for both gates, in `locatePlaybackHandler`).

**Fault.** With layers 1–3 quieted (walker throws, mute-set throw, plist
chains, speaker-protection gate), the same ringtone handler declines the
same finished route one step later, at
`RoutingHandler_Playback_GenericConfig1.cpp:252`: the route's
software-volume mode must be the packed pair
`(present, kHardwareOnlyReadOnly)` — present-flag in bit 32 over the
mode's low 32 bits, expected value `0x1_00000003`. The virtio plugin's
device reports `SoftwareHardwareMix`, so the precondition fails and the
handler *throws* a `std::logic_error` — unlike the SP gate's quiet
decline — which unwinds past the route's own teardown into
`RoutingManager.cpp:3520`: the route change fails `nort`, the session is
torn down onto `Null_Device`, and the guest is silent with the volume
dead. iPadOS 26.6.2 logs this as a bare "Precondition failure."; iOS 27
still carries the assert text
`softwareVolumeModeForPerDefaultScope.has_value() && softwareVolumeModeForPerDefaultScope.value() == VolumeControl::SoftwareVolumeMode::kHardwareOnlyReadOnly`,
which is what named the fault.

**Reveal** (all Capstone-decoded, no literal address). The handler is the
one `locatePlaybackHandler` already resolves for the SP gate — the
function holding both the `HAL Speaker Protection is missing. Failing
route` format and the `RoutingHandler_Playback_GenericConfig1.cpp` file
name. Within it, the guard chain reads: `bl` a wrapper (ActivationParams
check, else logs `Aspen.cpp:1428` and returns 0; on hit it calls a map
getter that logs `Aspen.cpp:1445/1451` and returns the packed 64-bit
map entry), then `and xN, xRet, #0x1ffffffff` — the 33-bit packing mask
— then `add x9, xBase, #1` building the expected pair, `cmp`, and a
`b.ne` to the decline. The decline's discriminator among the handler's
three `PRECONDITION FAILURE (std::logic_error)` blocks (`:142`, `:252`,
`:270`) plus the `Aspen.cpp:729` one is `isVolumeModeComparison`: within
six instructions below a non-call branch, a `cmp` seen, then an `and`
whose immediate operand is exactly `0x1ffffffff` and whose preceding
word is a call. The inner exception-allocation labels (`cbz x19` to a
`mov w0, #0x10` sizing) pass every block-shape check; it is the mask
window that rejects them. Block layout matches the SP gate's: the
format's adrp+add 0x58 above the head, the file name's 0x2c above, the
sole entry the guard's branch, and an unconditional branch at the
pre-head — checked before anything is written.

**The write.** The comparison and its `b.ne` are left untouched; the
decline's log-block head — the `mov w0, #0xe` sizing the os_log —
becomes a `b` back to the comparison's own fall-through, so a failed
precondition lands on the continuation the handler already built. The
fall-through reloads its inputs from memory and never re-reads the
tested value, on either build. Idempotency is the SP gate's exact scheme:
a re-run finds an unconditional branch at the head and requires it to
decode to the comparison site's own successor. Verified on the real
iPadOS 26.6.2 and iOS 27 binaries: the expected sites on both
(comparison `b.ne` 0x1369c4 → head 0x138124, fall-through 0x1369c8;
comparison 0x1464e0 → head 0x1475d0, fall-through 0x1464e4), byte-
identical re-runs, and all four VirtualAudio verbs composing on one
staged copy with a clean second pass. Research detail:
`Research/Guest/virtualaudio_speaker_route_throws.md`.

## VirtualAudio's speaker-protection gate, second site — the play-and-record handler (2026-10-04)

`system-virtualaudio-cfw-speaker_protection_gate` (changed: one more site,
record `system-virtualaudio-cfw-speaker_protection_gate.playback_and_record`),
same binary, same verb `cfw patch-virtualaudio-sp-gate`, which now runs the
patch once per handler in `CustomFirmwareVirtualAudio.SPGateHandler`.

**Fault.** The guest's virtio sound plugin now publishes a microphone
(`Digital Mic`, port `pmbi`; `Research/Guest/virtio_sound_microphone.md`).
A recording app asks for a route that plays and records (`cpar`), which
`RoutingHandler_PlaybackAndRecord_GenericConfig1` builds in full —
aggregate of `Digital Mic` and `PuffinOutput`, a virtual stream on each
port — and then declines at `:368` with the same "HAL Speaker Protection is
missing. Failing route %s" the playback handler declined the ringtone route
with. Before the microphone existed the route never got that far.

**The site.** The decline's format is shared by three handlers; this one
is the handler whose function also references
`RoutingHandler_PlaybackAndRecord_GenericConfig1.cpp`
(`locatePlaybackHandler(in:file:)`, the same resolution with the other file
name; neither file name contains the other). The gate and its block have
the playback handler's shape on both builds: a `tbz w9, #0x0` into a log
block that opens `mov w0, #0x14; bl`, with an unconditional branch above
the block's head, and a fall-through that reloads what it reads from the
stack and is also the join of the handler's raw-mode log path.

**The write.** As for the first site: the log block's head becomes a `b`
to the gate's fall-through; the gate's own branch stays. Verified on the
real iPadOS 26.6.2 and iOS 27 binaries: gate 0xea274 → head 0xea588,
fall-through 0xea278; gate 0x10e468 → head 0x10e6f0, fall-through 0x10e46c;
both sites written in one run, a second run reporting both already patched.
The handler's volume-mode test (`and x28, x0, #0x1ffffffff` at 0xea3fc) is
a branch between two builds of the route, not a precondition, and is not
touched.
