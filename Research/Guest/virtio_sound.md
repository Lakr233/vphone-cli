# Guest audio through virtio-snd

`vphone-vm` has always configured a `VZVirtioSoundDeviceConfiguration` with a
host output sink and a host input source
(`VPhoneExecutable/VPhoneVirtualization/UI/VirtualMachine/VPhoneVirtualMachine.swift`),
and the guest never played a sound through it. Two separate faults stood in the
way. Either one alone is enough to keep the guest silent.

## Pages

- [The device and VirtualAudio's setup](virtio_sound/driver.md)
- [Root cause and route](virtio_sound/root-cause.md)
- [6. Playing past the first stop, at the right rate, without gaps (2026-10-03, night)](virtio_sound/playback.md)
- [Tones, volume and the speaker chain](virtio_sound/tones-and-volume.md)
