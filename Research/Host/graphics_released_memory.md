# Graphics Memory the Guest Took Back

Guests on an M1 crashed at random under load: signed code pages with foreign
content, kernel zones changed after free, compressed pages that no longer
decompressed. The damage was often an 8-bit image with 128-byte rows, or zeros.
The writer was the host's GPU, through mappings of guest pages that outlived the
guest's own use of them.

## Cause

`vphone-hv` runs ParavirtualizedGraphics in its own process
(`enableProcessIsolation = NO`). The guest returns graphics memory with a
*discard* followed by an *unmap*, and then reuses the pages.

- On the discard, `PGSharedBufferResource` drops its `MTLBuffer`. The buffer
  wraps a `mach_vm_remap` of the guest pages.
- A linear texture made on that buffer (`newTextureWithDescriptor:offset:bytesPerRow:`)
  is a resource of its own and retains the buffer. The mapping stays, writable and
  wired for the GPU.
- When the guest uses the memory again, `ensurePhysical` makes a second buffer
  for the new pages. The texture still points at the old ones, so the next draw
  or clear lands in memory that now belongs to something else.

The framework also has resources that do this correctly.
`PGDetachBufferResource` and `PGDetachHeapResource` keep the buffer, call
`detachBacking` on discard and `replaceBackingWithRanges:readOnly:` on the next
use, so its textures follow. It picks them if the task answers yes to
`supportsResourceDetachBacking`, `supportsBufferWithAddressRanges` and
`supportsHeapWithAddressRanges`. The task in the framework's own service process
does. `PGLocalTask`, the one for in-process use, does not implement
`addressRangesForVirtualPage:length:readOnly:` (the base class aborts), so the
framework never picks them there.

## Fix

`vphone_hv_gpu_detach.m` adds that method to `PGLocalTask` and answers yes. The
method walks the guest's page table with the task's own iterator and returns the
host addresses of the pages.

- The table, offset and length come from the guest. A range past the end of the
  task, a page outside guest RAM and a hole give no ranges, and the framework then
  raises, as it does for its own mappings. One read-only page makes the resource
  read-only.
- `detachBacking` waits until the GPU no longer uses the memory. After such a wait it
  often returns `NO` and has detached nothing; called again, it succeeds within a
  millisecond. The framework ignores the result, so our `discard` repeats the call
  before the framework runs its own. Nothing is written to the old pages afterwards.
  A command that is committed but not yet scheduled fails with an out-of-memory error
  instead. The guest waits for as long as the GPU still needs, as it does with the
  framework's own service.
- Every class, method signature and variable is checked first. If one differs, if
  the framework brings its own method, or if the GPU cannot detach, nothing is
  changed. The guest is then not protected, and the log says so once, with the chip
  and macOS version: `[PG] WARNING: released graphics memory stays mapped`.

| macOS | Framework read | Tests run | Guest run |
| --- | --- | --- | --- |
| 26.7.2 | yes | Apple M1 | Apple M1 |
| 27.2 | signatures | Apple M4 | no |
| 27.3 | yes | virtual Mac | no |
| 15.2 to 26.6, 27.0, 27.1 | no | no | no |

## Measured

A record of every mapping, on Apple M1 with macOS 26.7.2 and an iOS 26.5 guest that
starts five apps in a loop. *Stale* means writable, and still mapped more than one
second after the guest asked for the unmap.

| | Without | With |
| --- | --- | --- |
| Stale mappings, one scan every 0.9 s | up to 93, up to 409 pages | 0 in every scan |
| Stale mappings with a linear texture | all | none |

Two code pages were caught in the act without the fix. Both lay in a stale
mapping when they changed; one held an image mask, one was all zero.

`make -C VPhoneHypervisor test-gpu-detach` shows both halves on the GPU of the Mac
it runs on: a texture that writes the pages of a dropped buffer, and one that
follows a detached buffer.
