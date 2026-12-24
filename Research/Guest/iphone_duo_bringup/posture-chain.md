[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Posture chain rebuilt (2026-10-28)

## 2026-10-28 night session: posture chain rebuilt end to end (agent)

Three independent defects were found and fixed in one pass; the fold
pipeline now works end to end on `duotest-m5` (build 2.12.1-local.76f72608
and later).

### 1. Screen-off "wedge" = persisted closed hinge, not a wedge

Every boot came up dark with home/power/undim dead. `display.pose` told the
truth: `hinge: 1` (closed). SpringBoard honestly emulates a folded phone —
inner display asleep, and the (missing) cover display should be the lit
one. `GuestFoldPose.startOnStartup` replays the persisted hinge angle every
boot, so the last user fold direction survives reboots by design. The
"repeated fold-button clicking can light it" symptom was the open-direction
pose forcing a display update. Recovery is one call:
`display.posture {"position":"open"}`. The bootlogo-offset sighting on
0da674b5 matches: a closed-pose boot renders the boot logo for the cover
viewport inside the inner-sized window.

### 2. The orientation map's `deviceOrientations` was a hardcoded identity

`vpExportNativeOrientationMapping` published `@[@1,@2,@3,@4]`, but the Duo
inner panel mounts rotated: the scene's own
`deviceOrientationForSystemSpaceOrientation:` answers **[3,4,2,1]** (and
the forward table [4,3,1,2]) — measured live. Every
`GuestDisplayRotation.resolve` therefore translated interface requests
through the wrong device orientation; that is the entire 180°-flip bug
(interface 90 → stub device 4 → real table says device 4 presents 180).
The writer now exports both native tables (permutation-validated, identity
fallback for pre-selector scenes). After the fix, rotation 0/90/180/270
round-trips settle and posture open lands at interface 90 by design
(`setDevicePose`'s `desiredInterface`), no longer corrupted to 180.

### 3. Layer 2: the 3803cc4d publish path had been deleted, not broken

The rewrite that rebuilt the map writer dropped the entire mechanism that
made the cover viewport *apply*. Recovered by diffing strings against the
shipped 3803cc4d dylib and then observing that bundle live:

- **Invalidation pulse** — `FBDisplayManager sharedInstance` (the
  "compatibility monitor") holds the sources and the transformer. The old
  code flipped the primary `FBSDisplaySource._updatable` ivar (a raw BOOL
  ivar, no setter — method hooks fail, write by `ivar_getOffset`), called
  `updateTransformsWithCompletion:` (ABI v24@0:8@?16) — the armed
  `SBMainDisplayConfigurationTransformer` hook then replaces Main with the
  466×678 cover mode — and restored the flag in the completion.
- **Root geometry** — same-identity mode changes push no scene settings of
  their own. `updateUISettingsWithBlock:` (on each root server scene:
  SB-main, SB-systemAperture, SB-systemApertureCurtain) hands the block a
  `UIMutableApplicationSceneSettings`; `setFrame:` there is ABI
  **v48**@0:8{CGRect…}16 (not v40 — cost one build cycle). Setting the
  three frames to the live mainConfiguration bounds is what the old
  `___vpUpdateRootSceneGeometry_block_invoke` did.
- **Adoption** then runs natively through machinery that already exists:
  the hooked scene-geometry callback → `vpPropagateSceneBounds` → icon
  family 32→31 ("iPhone XX (D76)") → `_resizeWindowFrameToSceneBounds…`
  on every scene window (10–20 frames changed) — the same log sequence the
  3803cc4d reference boot produced.
- Ordering matters: adoption must run *after* the transform publishes. It
  is now scheduled from the transform hook's cover-success branch (once
  per generation), with a 0.25 s fallback in `vpSetCoverViewport` for the
  inner revert, deduped by `vpAdoptionCompletedGeneration`.

The manual workspace request path (`vpProcessViewportWorkspaceRequest`)
still refuses (layout state `elements=0`) but is no longer needed for the
viewport itself; it fires from `vpPropagateSceneBounds` under the same
guard as before.

### Verified this session (duotest-m5, 76f72608)

- 3× open↔closed round trips: every call `ok:true`, bounds
  669×951 ↔ 466×678 each time.
- Rotation matrix at open: 90 → 0 → 270 → 0, all settle.
- Cover state: home wakes it, centered correctly-proportioned clock
  presentation (12:55 AM matched wall time), root scene frames 466×678.
- Open portrait/landscape screenshots captured (/tmp/ev-*.png era).
- Host fold button now toggles open↔closed only (book stays in the Fold
  panel for diagnostics).

Still open: glyph 0.68 solidification (§3.3/K), lock-screen notification
width (§3.5/H), wallpaper gate default (§3.4), full acceptance matrix with
touch (A–F), cleanup (I), module commits (J). The cover presentation's
content is a clock-style cover screen; rich cover UI (dock/notifications
on cover) has not yet been acceptance-checked.
