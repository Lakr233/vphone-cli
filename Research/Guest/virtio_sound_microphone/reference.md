[Microphone input through virtio-snd](../virtio_sound_microphone.md)

# 1. The reference implementation: `AVIOStream` input in the macOS plugin

## 1.1 Device construction (`AVIOPlugin halInitializeWithPluginHost:`, 0xe08)

Per `AppleVirtIOSound` service: `IOServiceOpen` on the plugin's own task, then
three registry counts through a shared helper (`0x1ab8`) —
`AVIOSoundJackCountKey`, `AVIOSoundStreamCountKey`, `AVIOSoundChannelMapCountKey`
(strings at 0x6d57/0x6d6d/0x6d85). The **jack count drives the control set**
(§1.3); the stream count drives the enumeration loop.

Stream enumeration, one `PCM_INFO` (selector 1) per virtio stream ID, parsed
out of the 32-byte `virtio_snd_pcm_info`:

| Struct offset | Field | Use |
| --- | --- | --- |
| +0x08 (u64) | formats | preference ladder, §1.2 |
| +0x10 (u64) | rates | **gate: bit 7 (48000 Hz) must be set or the stream is skipped entirely** (`tbnz w9,#0x7` at 0x1234; the ASBD is built at a hardcoded 48000.0) |
| +0x18 (u8) | direction | 0 → scope `'outp'`, stream name "Output Stream"; 1 → scope `'inpt'`, stream name "Input Stream" (0x11a4-0x11d4) |
| +0x1a (u8) | channelsMax | ASBD `mChannelsPerFrame` |

Each accepted stream becomes one `AVIOStream`
(`initWithDirection:('inpt'/'outp') withPlugin:`, 0x13f4), with:

* a serial `dispatch_queue_create("com.apple.AVIOStream.data", NULL)`;
* an `IONotificationPort` whose dispatch queue is that same queue — async
  completions are delivered on it (this is why every handler begins with
  `dispatch_assert_queue$V2`);
* `_volume = 1.0f`, state machine `Initial → SetParameters → Prepared →
  Started → Stopped → Released`.

For each rate the device advertises, a copy of the 48 kHz
`ASDStreamFormat` is made with `setSampleRate:` + `setMinimumSampleRate:` +
`setMaximumSampleRate:` pinned to that rate, then all copies go to
`setPhysicalFormats:` and the 48 kHz one to `setPhysicalFormat:`.

Registration is by direction (0x1500-0x1550): `[device addInputStream:stream]`
for `'inpt'`, `[device addOutputStream:stream]` for `'outp'`. The macOS plugin creates and registers
input streams unconditionally, on the same device as the output streams.

Device-level properties the input path needs: `setCanBeDefaultInputDevice:` is
among the three `setCanBeDefault*:` calls (0x1080-0x109c),
`setInputSafetyOffset: 100` (0x10cc), and `setTimestampPeriod:
rate × 260 / 1000` (0x10f4) — the input side shares the device clock, exactly
as `virtio_sound.md` §6 already established for output.

## 1.2 Format selection (the formats bitmap, 0x11dc-0x1234)

First matching bit wins, in this order — the winner sets
`mBitsPerChannel` and the `'lpcm'` flags:

| bit (`VIRTIO_SND_PCM_FMT_*`) | format | bits | flags |
| --- | --- | --- | --- |
| 19 | float32 | 32 | 1 (float) |
| 20 | float64 | 64 | 1 (float) |
| 18/17 | S32 | 32 | 4 (signed int) |
| 12/11 | S24 packed / S24 | 24 | 4 |
| 6/5/4 | S18?/S16 variants | 16 | 4 |
| 3 | U8 | 8 | 0 |

`VZHostAudioInputStreamSource` offers float32/48 kHz like the sink, so the
guest plugin's existing `VPVirtIOSoundChooseFormat` preference already
matches Apple's ladder for the formats that matter.

## 1.3 The input control set (0x159c-0x177c)

After the stream loop, per direction (the guest plugin builds the same set
for each of its two devices; `virtio_sound.md`, validation item 5):

* Output, when `hasOutput`: `ASDSelectorValue` `'ispk'` named "Speakers" →
  `ASDSelectorControl` (`initWithIsSettable:YES element:0 scope:'outp' …
  andObjectClassID:'dsrc'`) → `addValue:` / `setSelectedValues:` →
  `[device addControl:]` → `_addMuteAndVolumeControlsInScope:'outp'`
  (0x1b48).
* Input, when `hasInput` (0x168c onwards): the identical shape with
  **`ASDSelectorValue` `'imic'` named "Microphone"**, scope `'inpt'`, then
  `_addMuteAndVolumeControlsInScope:'inpt'` — **mute and volume controls in
  the input scope too** (the assert at 0x6e4b names both scopes legal).

Same lifecycle constraints as the output controls apply on the guest
(`virtio_sound.md` item 5): build through the explicit-class initializers,
add after device activation, never `booleanValue`.

## 1.4 Stream start (`-[AVIOStream startStream]` block invoke, 0x40e0-0x4290)

On the stream queue, the state machine runs
`SET_PARAMS` (selector 3, 24-byte struct) → `PREPARE` (selector 4, scalar) →
**if `direction == 'inpt'`: submit the initial receive buffers — the loop at
0x41a8-0x41b8 calls `_readInputIntoRingBuffer` exactly four times
(`kInputInitialBuffers = 4`), after asserting the ring holds at least four
periods** → `START` (selector 5).

Those four periods in flight then keep themselves alive: every completion
submits one more (§1.6). There is **no timer on the input side** — unlike the
output side's 1/24 s flush timer, capture is completion-driven.

## 1.5 RX submission (`-[AVIOStream _readInputIntoRingBuffer]`, 0x4410)

Asserts on-queue, `direction == 'inpt'`, `isStreaming`, ring present. Ring
geometry (the C++ `AVIOStreamRingBuffer`, layout recovered from
`readInputFrames` and this function):

| offset | field |
| --- | --- |
| +0x00 | u32 direction (0 = Output, 1 = Input) |
| +0x08 | `uint8_t *_buffer` |
| +0x10 | u32 capacity, bytes (assert `capacity % period == 0`) |
| +0x14 | u32 period, bytes |
| +0x18 | u32 bytesPerFrame |
| +0x20 | u64 readPosition — advanced by the HAL pull |
| +0x28 | u64 writePosition — advanced by completions, a period at a time |
| +0x30 | u64 inFlightPosition — advanced at submission |
| +0x38 | u8 detached |

Submission gate: `capacity − (inFlight − read) ≥ period`, else return
(a full ring means the HAL is not keeping up; capture pauses, nothing is
overwritten or dropped). Then:

```
slot = _buffer + (inFlight % capacity);   // never straddles the end
inFlight += period;
```

and the transfer itself (0x45c0-0x45ec) — the exact RX counterpart of the
plugin's TX call:

```c
uint64_t references[8] = {0};              // kOSAsyncRef64Count, zeroed
references[1] = paciza(completion_trampoline);   // kIOAsyncCalloutFuncIndex
references[2] = retained_block;                  // kIOAsyncCalloutRefconIndex
uint64_t streamID = self->_virtioStreamId;   // 1 scalar in
size_t periodBytes = period;
IOConnectCallAsyncMethod(
    connection,
    9,                                       // kVPVirtIOSoundSelectorRead
    IONotificationPortGetMachPort(asyncPort),// wake port (queue-owned)
    references, 3,
    &streamID, 1,                            // input scalars
    NULL, 0,                                 // no input struct
    NULL, NULL,                              // no output scalars
    slot, &periodBytes);                     // output struct = the ring slot
```

Three async reference slots are passed (same `kAsyncReferenceCount` the guest
plugin already uses for TX), in IOKit's own layout: slot 0 is reserved for
the wake port, `references[1]` (stored at `sp+0x78`, 0x4584) is the C
trampoline signed `paciza` (0x4ec4), `references[2]` (`sp+0x80`, 0x4590) the
retained Objective-C completion block as the refcon. If the call fails
synchronously, the completion block is invoked immediately with
`(kern_return, 0)` (0x45f8-0x4620).

The completion block's type encoding is `v16@?0i8I12` —
`void (^)(kern_return_t result, UInt32 bytesTransferred)`.

## 1.6 RX completion (trampoline 0x4ec4 → block invoke 0x4fd0)

The trampoline receives the refcon (the block) from IOKit's async
machinery, invokes the block with whatever IOKit passed after it left in
place (`x1`, `x2`), and releases it. The block **reads neither**: the invoke
(0x4fd0) keeps only its own captures across `dispatch_assert_queue`. On the
stream queue:

1. `ring->didWriteInputInFlightBytes()` (0x54dc) — takes the ring alone and
   advances `writePosition` by **one period** (`+0x14`), whatever the kernel
   reported. A completion is a period; a failed or short one is counted the
   same.
2. Retirement bookkeeping (`0x496c`) for the submitted ring — a stream whose
   ring was replaced mid-flight (`_ringBuffersToDelete` /
   `_deleteRingBufferIfDone:` / `_isActiveStreamingRingBuffer:`) retires it
   without resubmitting.
3. **If the completing ring is still the stream's current ring → call
   `_readInputIntoRingBuffer` again.** This is the steady-state loop: four in
   flight, one resubmitted per completion.

## 1.7 The HAL pull (`readInputBlock` getter 0x32b4 → invoke 0x3350)

The getter **rebuilds and returns the block on every call** — it is a property
*getter override*, and this is Apple's own answer to the ASD
releases-blocks-on-stop behavior the vphone plugin works around with
`installIOBlocks` (`virtio_sound.md` §6): the macOS plugin never lets the
property read nil. (The device-level `getZeroTimestampBlock` /
`willDoReadInputBlock` / `willDoWriteMixBlock` getters, 0x2358/0x2434/0x24e0,
are the same pattern.)

The invoke is `AVIOStreamRingBuffer::readInputFrames` inlined — signature the
full IO-block shape `(int)(UInt32 frameCount, const
AudioServerPlugInIOCycleInfo *cycleInfo, void *mainBuffer, void
*secondaryBuffer, UInt32 clientID)`:

1. `byteCount = bytesPerFrame × frameCount`;
2. **if `byteCount > capacity` or `byteCount > (writePosition −
   readPosition)` → `bzero(mainBuffer, byteCount)`** — an underrun delivers
   silence, never stale audio and never an error;
3. else `memcpy` out of `_buffer + (readPosition % capacity)`, split in two
   when the range wraps the end of the buffer;
4. `readPosition += byteCount` (assert `readPosition <= writePosition`);
5. optional gain: `volumeProcessor->process(frameCount, mainBuffer,
   (float)*(double *)((char *)cycleInfo + 0x50))` — the scalar the macOS
   plugin reads out of the cycle info; skipping this (gain 1.0) is fine for a
   first implementation.

So the input data path is: kernel fills slot → completion advances
`writePosition` and resubmits → the HAL's IO cycle pulls
`readInputFrames` → CoreAudio. The ring absorbs the rate mismatch; overrun
pauses submission, underrun gives silence.

## 1.8 `willDo*` answers (block invokes 0x3e0 / 0x4b4)

The device's `willDoReadInputBlock` / `willDoWriteMixBlock` answers are built
by the getters from the device's direction presence: `*willDo = <has that
direction>`, `*willDoInPlace = true`; the only error path is NULL out-pointers
(`'unop'`). The guest plugin answers the same way, for each device's own direction.
