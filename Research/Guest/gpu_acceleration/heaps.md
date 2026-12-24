[GPU Acceleration in the Guest](../gpu_acceleration.md)

# Heap textures and index buffers

## Heap Textures Have No CPU Layout

On the iPadOS 26.6.2 iPad Pro guest (cloudOS 26.4 driver, `standard` preset),
`cameracaptured` crashed at every boot and launchd throttled its restarts
(`successive crashes = 6`): `SIGSEGV`, `KERN_INVALID_ADDRESS` at `0xc`, on the
precompilation queue:

```
AppleParavirtGPUMetalIOGPUFamily +35956
NRFV3       -[ToneMappingCurves initWithWithContext:] +1076
NRFV3       -[RawDFInferenceGen initWithMetalContext:] +112
NRFV3       -[RawDFProcessor initWithCommandQueue:] +1048
NRFV3       -[NRFProcessorV3 prewarm] +224
CMCapture   PrewarmThreadSafeSBPs +9392
CMCapture   __FigCapturePreloadShadersInternal_block_invoke_2 +1084
```

While it crash-loops, any process that first touches AVCapture defaults waits
in a synchronous XPC to it. SpringBoard's main thread did, through the Control
Center sensor indicator's `AVCaptureDeviceDiscoverySession`, as soon as an app
started recording, and the guest UI froze until the VM was restarted. audiomxd's
`StartIO` for the recording blocked 18 s the same way, so the first recording
after each boot failed.

It is a bug in the guest's Metal driver, not the sandbox gate above:

- `-[ToneMappingCurves initWithWithContext:]` makes a shared `MTLHeap`
  (`setStorageMode:0`, `setSize:0xc800`), takes textures from it with
  `-newTextureWithDescriptor:`, and fills each with
  `-replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:`.
  `+1076` is the return address of that call.
- `AppleParavirtTexture` keeps a texture's CPU layout in the ivar `_dimension`.
  Every initialiser fills it except
  `-initWithHeap:resource:offset:length:descriptor:`, the one
  `-[AppleParavirtHeap newTextureWithDescriptor:]` uses.
  `-replaceRegion:…` (`0x8c28` in the 23E5207q driver; `+35956` is `0x8c74`)
  starts with `ldr x8, [x0, _dimension]; ldur x19, [x8, #0xc]`. That fault is
  at `0xc`. `-getBytes:…fromRegion:…` reads it the same way.
- The daemon has a Metal device. `FigCapturePreloadShadersInternal` takes
  `[[FigMetalContext metalDevice] newCommandQueue]` first and returns early
  when it is nil, and the faulting frame is a method of a real
  `AppleParavirtTexture`. `kernel-exp-paravirt_user_clients` therefore changes
  nothing here; a guest with it crashes the same way.

Any CPU upload into or readback from a heap-allocated texture faults on this
driver, in any process. The prewarm is where `cameracaptured` meets it at every
launch.

To reveal it in a driver, look for the ivar offset slot named `_dimension` in
`xcrun llvm-objdump --macho --objc-meta-data` (`0x6b7ac` in 23E5207q). List the
`ldrsw xN, [x8, #0x7ac]` loads of it with `ipsw macho disass <driver> --vaddr
0xdc8 --count 41000`. In 23E5207q these are every `AppleParavirtTexture` init
except `initWithHeap:…`, plus `dealloc`, `getBytes:…` and `replaceRegion:…`.

### Skipping the prewarm

`libvcamcaptured` removes the one call to `PrewarmThreadSafeSBPs`
(`VPhoneGuestComponents/VCamCaptured/Prewarm/`). Prewarming only compiles
shaders ahead of first use, and nothing waits on that function: it returns
nothing, stores no global and signals nothing. The rest of the preload still
runs. That includes the processor flags `FigCapturePreloadShadersInternal`
records, `DMPerformMigrationIfNeeded`, and the deferred shader cache copy.
Deferred photo processing waits up to 180 s on that copy's semaphore
(`FigWaitForDeferredShaderCacheCopyCompletion`), so skipping the whole preload
would not be safe.

The hook runs synchronously in the dylib's constructor, so it runs before the
daemon's own launch code, and only when
`/System/Library/Extensions/AppleParavirtGPUMetalIOGPUFamily.bundle` is
installed. The call site is found from the one exported symbol, with no fixed
address:

1. `FigCapturePreloadShaders` is `mov w0, #0; b FigCapturePreloadShadersInternal`.
2. In that function, before its return, exactly one
   `adrp x16; add x16, x16, #imm; pacia x16, xN`. This is the block's invoke,
   `__FigCapturePreloadShadersInternal_block_invoke_2`.
3. In the block, before its return, exactly one `ldr x0, [xN, #0x20]; bl`
   whose target is a function of CMCapture's `__text`. That is
   `PrewarmThreadSafeSBPs(commandQueue)`, with the queue as the block's first
   capture. iOS 27 has a second captured load in the block, but it calls a
   stub outside `__text`.

The `bl` becomes a `nop` (`vcc_patch_word`, which checks the old word first).
Over the real bytes, the scan gives these unslid addresses:

| Build | Internal | Block | Call | `PrewarmThreadSafeSBPs` |
| --- | --- | --- | --- | --- |
| iPadOS 26.6.2 (23G90), and the 26.6 cache | `0x1aeb2f06c` | `0x1aeb2f930` | `0x1aeb2fd68` | `0x1aeb300d4` |
| iOS 27.0 (24A435) | `0x1b0758ff0` | `0x1b07598c4` | `0x1b0759d10` | `0x1b075a070` |

`make -C VPhoneGuestComponents test-vcam-prewarm` runs the same scan over a
synthetic stream with these decoys and checks each refusal.

On a guest, check these:

- `/var/mobile/Media/SimulatedCamera/vcamcaptured.log` (and `vcamcaptured:` in
  the system log) has
  `gpu prewarm: internal 0x… block 0x… call 0x… -> PrewarmThreadSafeSBPs 0x…: skipped`,
  with the 23G90 addresses above. Any `gpu prewarm: kept, …` line names the
  step that refused.
- `logs.crashes` has no `cameracaptured` report newer than the update.
- `services.print` with label `com.apple.cameracaptured` shows
  `successive crashes = 0`.
- Starting a recording in an app neither freezes SpringBoard nor delays the
  first recording.

This does not fix the driver. NRF or RawDF processing during a real capture,
or any other heap texture upload, would still fault.

## Heap Index Buffers

Unity games drew their meshes scrambled: the right vertices joined into the
wrong triangles, so scenes broke into spikes and stretched faces, and a
full-screen quad came out as one triangle. Textures were correct. Seen on
2026-10-14 in Wing Fighter on iPhone17,3 iOS 27.0.1 and in Subway Surfers on
an iPad16,1 iPadOS 26.6.2 guest, both on the cloudOS 26.4 (23E5207q) driver,
bundle 2.9.4, host macOS 27.0.1 on an M4. It is not the userland version: both
bases showed it.

### Measured

A probe run from a launchd job draws a quad that should cover a 64×64 target
and counts the lit pixels. Every path through plain buffers covered 100%:
indexed and non-indexed draws, 16- and 32-bit indices, `indexBufferOffset`
from 0 to 128 and unaligned, `baseVertex`, instancing, `stage_in` layouts with
strides 12 to 44 and attribute offsets, half, short-normalised and
uchar-normalised formats, several streams, per-instance step functions,
`setVertexBytes`, shared buffers rewritten between frames, a 4 MiB
write-combined ring, blit uploads into private buffers, a 64 MiB buffer read
16 and 64 MiB in, and `newBufferWithBytesNoCopy`.

Buffers carved from an `MTLHeap` split by role. A shared heap of 8 MiB, its
first buffer filled with decoys, then six 64 KiB buffers each holding the
quad's vertices at 0 and its indices at 1024:

```
heap buf#1..#6 vb only (plain ib)              cover 100.0%  OK
heap buf#1..#6 ib only (plain vb)              cover   0.0%  BAD
heap ib, indexBufferOffset 70000 (64-bit cmd)  cover 100.0%  OK
heap ib, indexBufferOffset 1000 (16-bit cmd)   cover   0.0%  BAD
heap ib instanceCount:1 variant                cover   0.0%  BAD
heap ib baseVertex variant                     cover   0.0%  BAD
```

Vertex buffers from a heap work at any offset; index buffers from a heap fail,
unless the draw's own `indexBufferOffset` is large. Compute kernels read and
write heap buffers correctly, so the memory is right and the draw is wrong. One
more symptom points the same way: every heap buffer reports `heapOffset` 0.

### Why

`-[PGSerializerRenderCommandEncoder drawIndexedPrimitives:…]` has two
encodings per method: a compact command with 16-bit fields and a full one with
64-bit fields. In the 23E5207q driver:

| Method | Compact / full command | Choice | Truncating store |
| --- | --- | --- | --- |
| `…indexBufferOffset:` | 0x7 / 0x6 | `0x1421c cbnz x27` | `0x14284 strh w8, [x25, #0xa]` |
| `…indexBufferOffset:instanceCount:` | 0x9 / 0x8 | `0x140b0 cbnz x28` | `0x14120 strh w8, [x26, #0xa]` |
| `…instanceCount:baseVertex:baseInstance:` | 0x1d / 0x1c and 0xb / 0xa | `0x143b4 cbnz x20`, `0x143c4 cbz w24` | `0x14450 strh w8, [x26, #0x8]` |

The choice tests only the draw's own arguments: `indexCount`,
`indexBufferOffset` and, where the method has them, the instance and base
values must each fit in 16 bits. The stored value is `[indexBuffer parentResourceOffset]
+ indexBufferOffset`, and `parentResourceOffset` is a sub-allocated buffer's
offset in its heap, which the test never sees. An index buffer 64 KiB or more
into a heap is read from `(heapOffset + indexBufferOffset) mod 65536`: another
mesh's indices, which reference vertices that exist, so nothing faults. Vertex
bindings go through `setBuffers:offsets:…` with 64-bit offsets, and the
indirect `drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:…`
has only a 64-bit form.

Two more methods store `parentResourceOffset` in 16 bits and are not patched:
`drawPatches:…:patchIndexBuffer:…` and `drawIndexedPatches:…` (tessellation),
and `-[PGSerializerBlitCommandEncoder copyFromTexture:…toBuffer:…]` at
`0x230e0`. Mobile games rarely tessellate; the blit was not measured.

### The patch

`system-paravirt_gpu-cfw-heap_index_offset` turns each selecting branch into an
unconditional `b` to the full command, which the driver already sends whenever
a value does not fit, so the host accepts it. Each site is found by the
compact command's `mov w2, #size ; mov w3, #command` pair, unique in `__text`,
and the branch must lead to the full command's own pair; a driver laid out
otherwise is refused unchanged (`CustomFirmwareParavirtGPUIndexOffset`). The
cost is 12 to 28 bytes more per indexed draw.

Verified on the iPad guest with the patched driver in place: every heap row
above covers 100%, the plain-buffer probe is unchanged, and Subway Surfers
draws its menu scene and gameplay correctly.
