# Microphone input through virtio-snd

The speaker chain is in `virtio_sound.md`; this is the input side: what the
macOS plugin does to capture, what the guest plugin does, and what
VirtualAudio needed before a recording app's route would build. Sources, all
local:

* macOS `/System/Library/Audio/Plug-Ins/HAL/AppleVirtIOSound.driver`, arm64e
  slice, disassembled with `otool -tV` (offsets in §1 are that slice's).
  This is Apple's own virtio-snd HAL plugin, the reference the guest plugin
  was modeled on for output.
* The guest's own `AudioServerDriver`, dumped in the guest
  (`asd-guest-dump.txt`, `asdimp-out.txt` from the speaker work): it has
  `addInputStream:`, `setReadInputBlock:`, `setInputLatency:` and
  `setInputSafetyOffset:`, so the input API is there and
  `AudioServerDriver.tbd` needs nothing new (it binds whole classes).
* The guest's `VirtualAudio` binaries saved under `~/.vphone/va-analysis/`
  (iPadOS 26.6.2 and iOS 27.0), and audiomxd logs captured on a test guest
  (`mictest-ipad`, iPad16,1 / 26.6.2) while this was built.

## Pages

- [1. The reference implementation: `AVIOStream` input in the macOS plugin](virtio_sound_microphone/reference.md)
- [State, driver API, host and routing](virtio_sound_microphone/host-and-routing.md)
- [Guest plugin and validation](virtio_sound_microphone/guest-plugin.md)
- [7. The tunings were the board's, the microphone is the Mac's (2026-10-04)](virtio_sound_microphone/tunings.md)
