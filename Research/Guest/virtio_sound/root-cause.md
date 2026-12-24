[Guest audio through virtio-snd](../virtio_sound.md)

# Root cause and route

## 3. Inside the precondition failure (follow-up session, 2026-10-02)

The acoustic-ID fix (§2) holds — a fresh `audiomxd` restart on ipad-pro-13 logs
`Found device acousticID = 2029` and loads the AID2029 configuration — but
`RoutingSettings_J98.cpp:805` still throws. ipad-mini-01 (J410, also iOS 26.6.2,
its own AID8018 present) fails at the same line, and pcc-research-01 (iPhone17,3,
iOS 27) fails at the analogous `RoutingSettings_N71.cpp:1167`. In all three:

```
PlatformUtilities_Aspen.mm:154   ProductID to int is: 195|196
RoutingSettings_{N71:1073|J98:400}   Input processing disabled
RoutingSettings_{N71:1166|J98:804}   Creating subport config for spatial recording
RoutingSettings_{N71:1167|J98:805}   PRECONDITION FAILURE (std::logic_error).
VirtualAudio_PlugIn.mm  PlugIn initialized ? 1 / VA Init Status: 1
```

`PlatformUtilities` ProductID 195 selects the N71 (iPhone) routing settings,
196 the J98 (iPad) ones — every current iPhone and iPad guest walks the
"input processing disabled" path, and on that path the spatial sub-port
configuration is never built while the mode is advertised, so the builder
throws and VirtualAudio never initializes. Since real hardware takes the same
ProductID branch, something the VM lacks — not the branch itself — keeps the
configuration from being built there.

### Disassembled mechanics (iPadOS 26.6.2 plugin, offsets in the file)

`/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio` is a standalone
arm64e Mach-O with its local symbol table intact — pulled from the running
guest with `files.read` (7,356,608 B; saved with the iOS 27 copy in
`~/.vphone/va-analysis/`). `otool -tV` on it gives:

* The three builders (`0x4988c0` spatial, `0x498ae0` multicam, `0x498d00`
  webcam) all follow one shape: if the mode is not advertised (`tbz w0,#0`)
  return NULL quietly; if it is advertised but `*(this->subportConfig)` is
  NULL (`ldr x8,[x19]; cbz x8`), log at J98.cpp:805 and throw
  `std::logic_error("Precondition failure.")`.
* The subport-config slots are constructor locals at `sp+0x1a70/0x1a78/0x1a80`
  (webcam/multicam/spatial), zeroed at `0x47452c-0x474548`.
* Advertisement inputs: `x24 = MGGetBoolAnswer(DeviceSupportsStereoAudioRecording)`
  captured at `0x47769c`, webcam answer stored `[sp+0xf8]` at `0x4776c0`;
  both feed the guard-dispatcher at `0x477c80…` (one-shot flags
  `0x6fc468…0x6fc4b8`) which calls the three builders at `0x4938c8`,
  `0x493914`, `0x493960`.
* Config-building blocks for the three modes do exist in the constructor
  (`0x48ee24` spatial → stores the slot at `0x48ef94`, `0x48f04c` multicam,
  web-cam variant near `0x48f378`, second multicam/webcam variants at
  `0x4916b0`/`0x491a78`). They look the configuration names up in the
  `graph_configurations.plist` database through `0x4d8be0` (misses log
  `DSPGraphConfig_Utilities.cpp:437 Graph collection missing expected key`
  and zero the output — that message never appears in any guest log).
* What was **not** found statically: the branch chain on the
  "input processing disabled" path that is supposed to fill the three slots
  before the guard-dispatcher runs. The obvious build blocks are reached from
  `0x4776f8 b.ne 0x48e8c4` — the branch for devices whose webcam is *not*
  advertised and whose ProductID is *not* 195/196. Manual tracing of the
  180 KB constructor did not close the gap; instrumenting a patched copy of
  the plugin (below) is the fast way to see which path runs.

### What VirtualAudio does with our HAL device

Nothing, so far. Its `HALDeviceManager` processed only `Null_Device`
(`DeviceFactory.cpp:144 Unhandled UID "Null_Device"`); device 37
(`VPhoneVirtIOSound:0`) is activated by the HAL but never "[Added]" to
VirtualAudio. Setting `VPhoneVirtIOSoundTransportType` to `vrtc`
(kAudioDeviceTransportTypeVirtual) changed nothing. Physical devices reach
the factory through a creator registry (`unordered_map` at `0x6da2f8`,
lookup `0x1cf0f0`, dispatch `0xe0c8c-0xe0dcc`) that the routing settings
populate (the N71 mic builder at `0x2be594` registers per-mic creators, e.g.
`bottom_mic2`), so until init completes there is no built-in device for a
speaker route either — fixing playback needs both the throw fixed *and* the
virtio device registered in that registry.

### Ruled out

* **Tuning-directory naming.** The AID2029 directory is used where it should
  be; `graph_configurations.plist` (`CommonData`: `tuningPath =
  /Library/Audio/Tunings/AID2029/VAD`, `tuningFilePrefix = ""`) maps every
  mic mode to graphs that exist (`stereo_recording` → `stereo_recording_no_tap`,
  `spatial_video_recording`, `multicam` → `multicam`). The
  `/Library/Audio/Tunings/J820/VAD/v201_speaker_*.dspg` lookups that fail
  (`RoutingSettings_Aspen.cpp:3287/1870/1889`, loader `0x4283d4`, called from
  `0x4310dc` with chainType `'clhs'`) are non-fatal, and no image ships a
  `J820` directory, so real hardware fails them too — they are not the blocker.
* **Stale MobileGestalt cache.** The cache directory is empty (the previous
  session's deletion stuck); answers are computed live. Writing
  `com.apple.MobileGestalt.plist` (the file libMobileGestalt actually opens —
  it logs `Could not open …/com.apple.MobileGestalt.plist` when absent) with
  `CacheExtra {DeviceSupportsStereoAudioRecording: 0,
  AVGQ3J3FEVOOCNOKKTK3XQPUQ47DYY: 0}` did not change the outcome: the
  device-tree-backed answer bypasses `CacheExtra` (or the full
  `CacheData`/`CacheUUID`/`CacheVersion` schema is required — those key
  strings are in libMobileGestalt).
* **Our device's transport type.** `usb ` → `vrtc` made no difference (above).

## 4. Root cause found and fixed: `ProductIDOverride` (same session, evening)

The missing input was the **ProductID**. `PlatformUtilities_Aspen.mm` derives
it in this order (`0x2fa638` in the 26.6.2 plugin):

1. A defaults key, read by `RunTimeDefaults.mm`: **`ProductIDOverride` in the
   `com.apple.audio.virtualaudio` domain** (its own debug knob —
   `Defaults key ProductIDOverride was defined to %u`, `0x2fa638`).
2. A table lookup over a MobileGestalt class answer — table at `0x50cfd0` =
   `[195, 0, 196, 199, 0, 198]`. These five values are **simulator/research
   classes**: every one of them makes the routing constructor take its
   "input processing disabled" path (§3: `pid ∈ {195,196}` or the
   `DisableInputProcessing` default — *another* `RunTimeDefaults` key,
   `0x2735d8` — forces it), which never builds the spatial/multicam/webcam
   sub-port configurations, so the builders throw.
3. Real hardware never reaches that table: `MGGetProductType` (`0x9135c`)
   maps the actual model to a real ProductID, and for acoustic-id devices
   the id *is* the acoustic id (`Product with AcousticID '%d' is handled`,
   chip range 2025–2035 → the J-boards).

The vphone600 research platform lands on **196** ("iPad simulator"), which is
in the skip-set — hence every iPad guest threw at `RoutingSettings_J98.cpp:805`
and every iPhone guest at `RoutingSettings_N71.cpp:1167`, while real devices
never do.

### The fix

> **Superseded (2026-10-03).** Do not store this value. The plugin supplies
> `ProductIDOverride = 8010` in-process on an iPad or iPhone guest and vphoned
> stores the same (§6, "Nothing left to set by hand"). 198 has no
> ringtone-preview category, so with it tones stay silent; a guest that still
> carries a stored 198 needs nothing done, the stored value gives way to
> both. What follows is how the override was found.

```
vphone-launchpad-cli guest rpc <machine> settings.set \
  '{"domain":"com.apple.audio.virtualaudio","key":"ProductIDOverride","value":198,"type":"int"}'
```

198 (`0xc6`) is one of Apple's own class values (the table's sixth entry) and
the only one that satisfies both gates found:

* not 195/196 → the J98 constructor builds the mode configurations
  (`Creating subport config for …` at :804/:816/:855 all run, no throw);
* accepted by `ActuatorSettingsFactory_Aspen.cpp:172`'s ProductID switch
  (`0x36d4f0`) — overriding to the acoustic id 2029 fixes routing but throws
  `Invalid Product Type` there, killing init a few lines later.

Verified live on both iPad guests (audiomxd restart): `PlugIn initialized ? 2`,
**`VA Init Status: 0`**, no exceptions, and the route comes up — `VirtualAudio_Device: type vdef; id 65 … agg dev "VAD [vdef] AggDev 1"`, the
`ap:ha:nd:of:fd:ev-screen`/AP ports publish, and a ringtone preview in
Settings ▸ 声效与触感反馈 ▸ 电话铃声 produces real `AQMEIO_HAL` output
activity. One benign exception remains (`noct`/`crng` category lookup in the
routing database — 198's route set is a simulator's).

## 5. The route to the virtio device exists — it is called `PuffinOutput`

With init fixed (§4), `VirtualAudio_PlugIn.mm` processes every HAL device and
its `DeviceFactory` creates a `PhysicalDevice` only for UIDs it knows. Two
tables in the 26.6.2 binary decide:

* a device filter allow-list at `0x6b4668` — `Null_Device`, `Actuator`,
  `Halogen`, `Hawking`, `Flicker`, `Penrose` (the "AllowOnlyNull" filter mode
  in `HALDeviceManager`);
* a per-UID handler table built in the `0xe002c` device-state handler —
  `PuffinOutput`, `Actuator`, `AOP Audio-1`, `HP16Mic`, `Digital Mic`,
  `DigitalMic`, `Mic`, `Hawking`, `Flicker`, `Penrose`, `Halogen`, …

`VPhoneVirtIOSoundDeviceUID` (the plugin's existing knob) renames our device,
so each family was tried live by restarting `audiomxd`:

| UID | Result |
| --- | --- |
| `VPhoneVirtIOSound:0` (default) | `Unhandled UID` — claimed by nothing |
| `Halogen` | PhysicalDevice created, publishes `plqi`/`plqo` (LDCM) ports |
| `Hawking` | publishes `phki` input port only (mic family) |
| `AOP Audio-1` | ASD binds dependencies (`IOPAudioLPMicDevice`, `IOPAudioIOBufferDevice`), rtaid Detector node, no output port |
| **`PuffinOutput`** | **`pspk` speaker port published, routable, and the VAD aggregate is built with `master = PuffinOutput`; the vdef's stream then binds `actual strm: id 38` — our virtio stream — with `associated ports: { pspk; PuffinOutput }`** |

"Puffin" is the Apple-silicon host-audio codec family, and the research
platform is exactly a virtual Apple-silicon Mac — which is why its built-in
output device name slots straight into the iOS routing tables.

### The remaining crash

Playing a ringtone with the `pspk` route deadlocks `audiomxd` within seconds:
CoreMedia's `MXInitialize → FigVAEndpointManagerCreate →
vaemCurrentRouteHasVolumeControlListenerGuts →
CMSMUtility_GetCurrentOutputPortAtIndex` blocks on a mutex held across the
`ASDTDeviceManager` background thread (`AudioServerDriver`'s device manager,
the same layer whose `ASDTDeviceManager: Started background thread.` line
appears in every boot), then abort()s — and the poisoned state makes every
subsequent `audiomxd` launch die the same way (17 crash reports,
`~/.vphone/va-analysis/crash2.json`). Deleting the UID preference alone does
not stop the loop; a **guest reboot clears it** (verified: `audiomxd` back,
`VA Init Status: 0`, no new crashes).

Likely cause, to confirm next session: a `pspk` speaker promises CoreMedia a
volume-capable output port (`VolumeControl.cpp: Device PuffinOutput does not
support hardware volume range property` is logged and tolerated, but the
listener then blocks). Our ASD device must answer the volume/port property
queries a Puffin output answers — implementable in the plugin with the same
`AudioServerDriver` API. One instrumented build of `VPhoneVirtIOSound.driver`
logging entry/exit of its property callbacks while the `pspk` route is up
will pinpoint the call that never returns.

The direction suggested earlier in §4 — publishing through the
AudioServerDriver layer like `BuiltinAudioPlugin` — is already what
`VPhoneVirtIOSound.driver` does; the masquerade-by-UID experiments above are
the cheap form of it, and implementing the missing volume/port property
callbacks is the completion of that path. The iOS 27 binary
(`VirtualAudio-ios27`) is saved for the N71-side port of the same fix.
