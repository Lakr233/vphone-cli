[VirtualAudio speaker-route throws — the patch that made audiomxd survive](../virtualaudio_speaker_route_throws.md)

# Layer 4 — the volume-mode precondition at :252 (2026-10-03, decoded)

The SP-gate patch landed and the capture after it
(`/tmp/va-analysis/spgate-ring.json`) proved `:223` gone — and exposed
the next decline one step down the same handler:
`RoutingHandler_Playback_GenericConfig1.cpp:252`, logging as a bare
`Precondition failure.` on 26.6.2, with StartIO still landing on
`Null_Device`. Same finished route, same teardown; one gate deeper.

**What the precondition is.** iOS 27's build kept the assert text that
26.6.2 strips to the bare string:

```
softwareVolumeModeForPerDefaultScope.has_value() &&
softwareVolumeModeForPerDefaultScope.value() ==
    VolumeControl::SoftwareVolumeMode::kHardwareOnlyReadOnly
```

The route's per-default-scope software-volume mode must be present and
be `kHardwareOnlyReadOnly` (enum 3). The virtio plugin's device reports
`SoftwareHardwareMix`, so the test fails on every VM device — same shape
as the SP gate: a hardware assumption no virtual device can satisfy.
Unlike the SP gate's quiet decline, this one *throws* a
`std::logic_error` (libc++: no VirtualAudio EXCEPTION template, so the
capture shows only the OS log's `Precondition failure.` line), which
unwinds past the route's own teardown into `RoutingManager.cpp:3520`'s
catch: route change failed `nort`, session torn down onto `Null_Device`,
silent with the volume dead. This — not the SP gate alone — is the layer
the "no sound and the volume won't move" report names.

**The guard chain** (identical instruction-for-instruction on both
builds; addresses are 26.6.2, iOS 27 in parens):

1. `bl` a wrapper (0x1450e0 / 0x14ed4c-equivalent): checks
   ActivationParams — a miss logs `Aspen.cpp:1428` "Missing
   ActivationParams for connection %u" and returns 0 — else calls the
   map getter and returns its low 40 bits.
2. The getter (0x143f34): map lookup; a miss logs `Aspen.cpp:1451`
   "Extended Volume description … absent", returns 0; a hit logs
   `Aspen.cpp:1445` "PerVAD Volume description … present" and returns
   the packed 64-bit map entry verbatim.
3. `and xN, xRet, #0x1ffffffff` — the 33-bit packing mask: present-flag
   bit 32 over the mode's low 32 bits.
4. `add x9, xBase, #1` — the expected pair `0x1_00000003`
   (`(1<<32)|kHardwareOnlyReadOnly`), built as base+1 because the
   compiler materialized `0x1_00000002` for a sibling compare.
5. `cmp` / `b.ne` to the decline (guard at 0x1369c4 / 0x1464e0; decline
   block head 0x138124 / 0x1475d0; comparison fall-through 0x1369c8 /
   0x1464e4).

The fall-through reloads its inputs from memory (`ldr x8,[sp,#…]`;
`ldr xN,[x8,#0x48]`) and never re-reads the tested value, so landing on
it after a failed compare is safe. The decline block's layout matches
the SP gate's: PRECONDITION format adrp+add 0x58 above the head, file
name 0x2c above, sole entry the guard's branch, pre-head an
unconditional branch — checked before any write.

**The fix** is the fourth binary patch,
`system-virtualaudio-cfw-volume_mode_precondition` (verb
`cfw patch-virtualaudio-volume-gate`, see
`Research/0_binary_patch_comparison.md`): the comparison and its `b.ne`
are left intact; the decline's log-block head — the `mov w0, #0xe`
sizing the os_log — becomes a `b` back to the comparison's own
fall-through, so the failed precondition lands on the continuation the
handler already built. The handler is the same one
`locatePlaybackHandler` resolves for the SP gate (SP format + file name;
exactly one function holds both), and among that handler's three
PRECONDITION declines (`:142` guard `tbz`@0x135fe0, `:252` ours, `:270`
guard `cbnz`@0x1367dc) plus `Aspen.cpp:729`, ours is the only one whose
guard sits within six instructions of a `cmp` and an `and` with
immediate `0x1ffffffff` whose preceding word is a call — the mask
window is the discriminator. Verified offline on both pristine builds:
exact sites, real writes (`29 fa ff 17` @0x138124; `c5 fb ff 17`
@0x1475d0), byte-identical idempotent re-runs, and all four VirtualAudio
verbs composing on one staged copy with a clean second pass.

**Open risk, accepted per playbook:** downstream, the route now proceeds
in `SoftwareHardwareMix` with whatever volume description the map holds
(a degenerate 0..0 dB range is plausible). Sound returning is the
expectation; volume-adjust behavior after it is the next thing to
re-check, and the earlier HardwareOnly volume-mode suspicion is related
but separate. In-guest proof standard unchanged: `:252` = 0 and StartIO
on the `PuffinOutput` aggregate (`VAD [vdef] AggDev 2`), not Null_Device.
**Verified in the guest (2026-10-03, night).** On a new iPad16,1 / 26.6.2
guest with all four VirtualAudio patches applied by `cfw install`, a ringtone
preview logs `PerVAD Volume description of scope 1 present for route
[ Category: 'crnp'; Mode: 'imdf' ]`, no `Precondition failure`, no `nort`, and
its I/O context is `PuffinOutput (VAD [vdef] AggDev N)`. Volume adjusts
(`Setting hardware volume to -11.97 dB` on device `PuffinOutput`). What still
kept the tone silent after that was not routing: see `virtio_sound.md` §6 for
the plugin faults and §7 for the haptic track.
