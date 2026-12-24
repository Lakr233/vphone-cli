# VirtualAudio speaker-route throws — the patch that made audiomxd survive

`system-virtualaudio-cfw-speaker_route_throws` (declared in
`FirmwareGuestSystemPatchSet`, applied by `cfw install` and
`cfw update-environment` through `patchMachO`, verb `cfw patch-virtualaudio`).

## Pages

- [The walker and its patch](virtualaudio_speaker_route_throws/patch.md)
- [The mute dispatch](virtualaudio_speaker_route_throws/mute-dispatch.md)
- [The gate is the category: RingtonePreview drops the device from discovery (2026-10-03, session 5)](virtualaudio_speaker_route_throws/category-gate.md)
- [Layer 4 — the volume-mode precondition at :252 (2026-10-03, decoded)](virtualaudio_speaker_route_throws/volume-mode.md)
- [Layer 5 — the singleton a guest never gets, and the null gate (2026-10-24; third cut, after a guard and an early publish)](virtualaudio_speaker_route_throws/null-gate.md)
