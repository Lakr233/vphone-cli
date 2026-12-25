[Patch comparison](../0_binary_patch_comparison.md)

# OpenGL ES

## GLES signed depth clipping (2026-11-09)

`dyld-cfw-gles_depth_clip`
pairs GLES vertex-depth conversion with renderer viewport correction.
It and its compiler-cache dependencies have no OS version gate; binary
semantics determine capability before writes; unsupported fresh pairs are
skipped, and installed pairs retain coherent state. On the measured
iOS 26.6.2 and iOS 27.1 guests with cloudOS 26.4, valid negative-z
triangles become visible
and occlude farther triangles in ES1/2/3. Depth-range, cache/reboot and
native Metal controls pass. The iOS 27 port resolves shared selector stubs
and split state addressing; the adjacent point, restart, ID-format and
orientation repairs admit iOS userlands by capability as well, and since
2026-12-25 the GPU driver by [what it does](#the-driver-decides-2026-12-25).
Both guests complete privileged environment updates with no pending patches.
See [discovery, transaction boundaries and validation](../Guest/gles_depth_clip.md).

## OpenGL ES in guests (2026-11-02)

Upstream issue Lakr233/vphone-cli#793: every `-[EAGLContext initWithAPI:]`
returned nil in a guest while Metal worked, so apps that need OpenGL ES refused
to start or aborted (WeChat's `OpenGLContextManager: root_ctx_ != nullptr`).
Three pieces make OpenGL ES render, each needed by the next.

**1. Kernel: the renderer name (JB-36, `kernel-cfw-paravirt_gles_renderer`).**
`gfxInitializeLibrary` (`libGFXShared`) loads
`/System/Library/Extensions/<name>.bundle` from the `IOAcceleratorES` service's
`IOGLESBundleName` / `IOGLESMetalBundleName`; `AppleParavirtGPU` had neither.
AGX personalities carry `IOGLESBundleName = AppleMetalGLRenderer`, and the
patch adds that key after `IOClass` in the `AppleParavirtGPUARM` personality in
`__PRELINK_INFO`. On 23E5207q the record is 609 bytes at file offset
`0x256824C`: the key's two lines, and the next lines' indentation shortened by
the same 76 bytes, so nothing else in the kernelcache moves. The patched XML must
parse to the original plus that key. Contexts are created from here on, but every
draw failed in the next two pieces.

**2. Compiler plugin: GLES modules (no binary patch; `VPhoneGuestComponents/GraphicLoader`).**
AppleMetalGLRenderer hands the backend AIR whose `air.language_version` is
`"OpenGL ES GLSL" 1.0.0`, with no `air.version` and with the argument metadata
the AGX backend reads: a buffer stops after `"air.read"`, most nodes have no
`air.arg_type_name` or `air.arg_name`. `MTLDowngradeAIRModule`,
`MetalModule::materialize` and `air::Reflection::create` index those
operands without checks, so `MTLCompilerService` crashed (`NamedMDNode::getOperand`,
then `MDString::getString`) on every GLES shader. The plugin now completes such a
module before the downgrade: every node gets the fields the Metal front end
writes after its own, in its order (`air.address_space`, `air.arg_type_size`,
`air.arg_type_align_size` for a buffer; `air.arg_type_name`; `air.arg_name`
except on a render target), derived from the entry point's parameter and return
types, and the module gets `!air.version = !{i32 2, i32 7, i32 0}`, the version
the guest's front end (metalfe-32023.921) writes and the plugin's target
(the value MTLCompilerService passes the plugin as `targetTriple` is a packed
version tuple, `0x700000002`). The guest's libLLVM C API cannot replace a
node's operand, so the module is printed, its argument lines extended, and the
text parsed back in the same context. `make -C VPhoneGuestComponents test-gles-air`
runs three guest-captured modules through the plugin on the host (same
GPUCompiler 32023) and into the host's Metal.

The plugin comes from the bundle (`guest-resources`), and an installed guest
used to keep the one it was restored with. `cfw update-environment` (and `cfw
install` without a restore tree) now replaces it when the bundle's differs and
reseals the GPU bundle (`[+] system-extensions-boot-gpu_bundle: compiler plugin
updated from this bundle`); tvOS guests, whose plugin is retargeted, are left alone.

**3. Driver: primitive restart (guest row 30, `system-paravirt_gpu-cfw-primitive_restart`).**
With shaders compiling, the host's `ParavirtualizedGraphicsGPUTask` threw
`NSGenericException: Invalid viewport index` replaying each GL command buffer
(caught with lldb on the task; Debugging Restrictions are off on this host). The
throwing handler is command 0x91, `setPrimitiveRestartEnabled:index:`, which
checks the index against `[device maxViewportCount]`; GL sends the restart index
itself, `0xffffffff`. The guest saw a GPU hang and restart. The serialiser method
now returns at entry: `0x174b4` `7f2303d5` `pacibsp` -> `c0035fd6` `ret`. Patched
alone, 23E5207q hashes to `1992ab68…24d3dc`; with the heap index patch, as the
installer stages both, `870ba415…3996d8`.

**Verified** on `glestest-iphone` (iPhone17,3 iOS 27.0.1, cloudOS 26.4, host
macOS 27.2, bundle built from this branch; plugin and driver delivered by
`vm set-bundle --update-environment`, kernel by the restore): EAGL APIs 1-3 OK,
`GL_RENDERER` "Apple Paravirtual device GPU", `GL_VERSION` "OpenGL ES 3.0 Metal -
105"; as root and as mobile, a shader draw reads back exactly; an ES 2 program
with a 2x2 texture, `mat4`/`float`/`vec4` uniforms and varyings reads back all four
texels; an ES 3 program with a uniform block, a flat `int` varying, `texelFetch`
and a `GL_PRIMITIVE_RESTART_FIXED_INDEX` strip split at `0xFFFF` reads back right
with the gap clear; an app drawing through `CAEAGLLayer` presented 1560 frames
with a rotating triangle on screen. No `MTLCompilerService` crash and no GPU
restart in those runs.

**Not covered.** Real apps (WeChat, the #463 game) were not run. The metadata
completion covers the argument kinds the probes produced (buffers, the vertex
fetch buffer, vertex id, textures, samplers, fragment inputs, position and
vertex outputs, render targets); an argument kind the reflection reads in a
layout the completion does not produce could still crash the compiler
service. With primitive restart no longer sent, a strip that draws vertex
65535 while restart is disabled is cut there. This includes ES2 and ES3's
initial or explicitly disabled state; row 33 addresses that gap.

## GLES signed depth capability and paired rollout (2026-11-10)

Row 39 resolves `GLDContextRec::setRenderViewport` and
`GLDContextRec::updateRenderViewport` from the renderer's local symbols.
The setter's three contiguous loads reveal the 48-byte `MTLViewport` field;
decoded stores and arithmetic in the updater reveal midpoint and far values.
A verified 16-byte executable header-padding trampoline corrects only the near
conversion. The configured compiler transforms only GLES vertex output.
Undo captures both branch and cave, and modified cache pages are re-attested.

Rows 35, 36 and 39 are probed without writes before any GPU refresh. Missing symbols,
images or semantic matches skip unsupported new capabilities. Missing selected
GPU/cache prerequisites skip the default depth pair too. An already installed
group is preserved when its transition cannot be completed; failures during
actual mutation, signing, verification or rollback discard the private clone.
The compiler is signed with an explicit identifier before hashing its installed
bytes. The receipt distinguishes skipped intent from preserved live patches.
See [reveal, state transitions and validation](../Guest/gles_depth_clip.md).

## The driver decides (2026-12-25)

Seven patches make up for what `AppleParavirtGPUMetalIOGPUFamily` leaves out when
it serialises Metal for the host: rows 30–34 and 41, and the heap index patch on
the [graphics page](graphics.md#heap-index-buffers-reach-the-host-whole-2026-10-14).
All were declared for cloudOS 26.4 only. The driver of cloudOS 27.2 (24B115) has
the same gaps, so an iPhone on it ran without them and no install said so.

The declarations have no version now. `CustomFirmwareParavirtGPUDriver` reads the
driver that the install leaves in the guest (the staged one, or the installed one
before its patches): relative method lists for the implementations, function
starts for their ends, `__objc_stubs` for the messages they send. The installer
asks it before any write.

| Patch | The driver has the gap | The driver closes it |
| --- | --- | --- |
| `system-paravirt_gpu-cfw-heap_index_offset` | the four compact commands resolve | each direct `drawIndexedPrimitives:…` adds `parentResourceOffset` and none stores 16 bits |
| `system-paravirt_gpu-cfw-primitive_restart` | command 0x91 resolves | `setPrimitiveRestartEnabled:index:` calls nothing |
| `system-systemhook-cfw-gles_upper_left`, `dyld-cfw-gles_blit_orientation` | the one render pass `writeDescriptor` does not send `yInvert`, and the driver names it nowhere | it sends `yInvert` |
| `dyld-cfw-gles_point_draw` | no implementation of `pipelineFlagsWithVertexVariant:fragmentVariant:`, or one that answers 0 | an implementation that answers something else |
| `dyld-cfw-metal_vertex_id_format` | it serialises pipelines with Metal's `serializeRenderPipelineDescriptor:`, where the patch acts | not readable |
| `dyld-cfw-gles_primitive_restart` | always: the driver has no command that carries a disabled restart | not readable |

A closed gap is reported as not needed, with the fact, and a patch from an
earlier install is reverted. Anything else is a miss with its reason. The cache
patches still have to find their own sites as before.

| Driver | Heap index sites | Restart | `writeDescriptor` | Usage flags |
| --- | --- | --- | --- | --- |
| 18.6 22G86 | resolve | `0x138c8` | `0xf348`, no `yInvert` | no implementation |
| 18.7.2 22H43 | resolve | `0x138c8` | `0xf348`, no `yInvert` | no implementation |
| 26.4 23E5207q | `0x1421c` `0x140b0` `0x143b4` `0x143c4` | `0x174b4` | `0x12d38`, no `yInvert` | no implementation |
| 27.2 24B115 | `0x14a20` `0x148ac` `0x14bc4` `0x14bd4` | `0x17da4` | `0x134b8`, no `yInvert` | no implementation |

All six repairs are needed on each of these four drivers.

In an iPhone17,3 guest with iOS 27.3.1 on cloudOS 27.2, a reproducer that reads
its pixels back drew 16 of 64 heap-indexed meshes and no indexed strip before
the update, and was aborted in `glReadPixels`. After it all 64 are there, and
strips with and without restart, points, vertex and instance IDs, and the
orientation of a drawable and of a blit are right. Not run in a guest: iOS 18.

## Native GLES follow-up (2026-11-02)

Rows 31–34 are selected by `standard` across iOS userland versions. Until
2026-12-25 they were tied to cloudOS 26.4; now
[the installed GPU driver decides](#the-driver-decides-2026-12-25).
Binary repairs are probed before writes. A newly unsupported vertex-ID
repair also skips primitive expansion; an unsupported installed renderer
repair preserves the installed GPU/compiler/renderer group.
Rows 35–36 now use the binary-capability checks described in the paired
rollout section above. TV, HomePod and HomeView presets exclude these six
patches. A missing plan enables none, and current guest selections can
enable declarations absent from an older boot plan.

**iOS 27.1 discovery (24A94425, 2026-11-10).** Image-local selector-stub
symbols are stale in this cache. Follow actual BL destinations and decode
ADRP/ADD into x1, verify the exact selector string, then verify the tail B
against exported `_objc_msgSend` entries in `libobjcMsgSend*.dylib`.
This recovers `setViewport:`, `format`, `setRenderPipelineState:`,
`methodForSelector:` and both nonindexed draw selectors; direct named stubs
remain supported on 23G90. The restart updater also uses ADD + LDRB/STRB
instead of indexed byte operations. Its pointer, index, normalized boolean
and context-store chain are all checked. No patch-site address is built in.
Read-only discovery passes for rows 32–34 and 39 on 24A94425, and recognizes
the installed 23G90 patches. A 24A94425 cache copy passes apply/repeat/undo:
only `.07` and `.44` change, and all 80 cache files are byte-identical after
undo and re-attestation. The selected regression tests pass (92 on the local
base; 99 with newer upstream tests). Privileged environment updates apply all
repairs on both guest releases with zero pending patches. iOS 27 improves from
176/224 to 224/224 depth samples, 6/35 to 35/35 point samples and 10/12 to 12/12
restart comparisons; the scene-compatible App improves from 39/45 to 45/45
and its triangles become upright. ID controls remain 24/24 and native Metal
28/28, so this particular ID probe does not establish a pre-port ID failure.
See [runtime corpus and limits](../Guest/gles_depth_clip.md#ios-27-runtime-validation-2026-11-10).

**Orientation, `system-systemhook-cfw-gles_upper_left` (row 31).** Reveal
AppleMetalGLRenderer's `AGX_GL_VIEWPORT_INVERT_CONFIG` / `UPPER_LEFT` strings
and `populateConfigData`, then follow `drawableInvert`, `drawablePBEInvert`,
`updateRenderViewport` and `updateRenderScissor`. SystemHook selects this
existing viewport/scissor path at constructor entry only while the installer
marker exists, preserving explicit environment values. It avoids the private
IOSurface attachment `yInvert` flag that had no effect in PV controls.
No Apple binary changes; opt-out removes the marker.

**Framebuffer copies, `dyld-cfw-gles_blit_orientation` (row 41).** The existing
upper-left setting fixes ordinary draws, but the internal blit disables viewport
transformation and PV loses attachment Y inversion. This leaves the Analytics
chart in [issue #941](https://github.com/Lakr233/vphone-cli/issues/941) inverted
even with `AGX_GL_VIEWPORT_INVERT_CONFIG=UPPER_LEFT` active.

Reproduce with GLES 3: render an asymmetric quadrant pattern into a single-sample
RGBA8 renderbuffer, then `glBlitFramebuffer` to a same-size `CAEAGLLayer` drawable
with equal full-size rectangles, `GL_COLOR_BUFFER_BIT` and `GL_LINEAR` or
`GL_NEAREST`, followed by `presentRenderbuffer:`. The copy is inverted while an
ordinary drawable draw and an offscreen-destination control are correct.
Reversing the destination Y bounds must still reverse the corrected image.

Reveal `_gldBlitFramebufferData` and `GLDContextRec::updateRenderViewport` within
their symbol-bounded executable spans. Follow the origin-byte comparison with
1 through the framebuffer/data/height loads and subtraction. Accept the iOS 26
indexed byte load and iOS 27 ADD/LDRB layout; resolve actual selector targets,
including shared ObjC stubs. Prove both position/UV submissions and six-vertex
triangle draws with viewport transformation disabled, consistent encoder and
context lifetimes, and six float4 Z/W pairs from the `(0, 1)` literal. The second
pass's pre-indexed slot load is valid; a post-indexed load is not equivalent.

Two BLs reach a generated 196-byte wrapper. For origin 1 it copies all six
positions and changes only `Y = height - Y`; other origins tail-call the original
setter. Source UVs, caller storage and the native ABI stay intact. The wrapper
uses bounded executable `__TEXT` page-tail padding before the next image,
separate from older header trampolines. Mixed calls, an occupied/orphaned body
or a changed previous program are refused before writing. Writes, re-attestation
and readback use the existing DSC transaction; repeats write nothing and undo
restores original bytes and page hashes without undoing other patches.

The default iPhone preset selects it without an iOS-userland
whitelist; non-iPhone presets exclude it. Discovery misses skip a new correction
or preserve an installed GLES group coherently. Use the existing patch selection
and environment-update flow to apply/revert, or
`cfw patch-gles-blit-orientation <cache> --dry-run` for read-only discovery.

Original iOS 26.1 (23B85), 26.6.2 (23G90) and 27.1 (24A94425) caches pass discovery,
apply, repeat, serialized undo and mapped-cache byte-identity checks. These are
binary checks, not runtime coverage for all three userlands. Production-generated
bytes on iOS 26.6.2/cloudOS 26.4 pass a separate local GLES 3 reproducer's 18
single-sample cases, with 288 screen and 288 readback samples, including reversed,
clipped and scissored copies and depth/stencil attachments. Off/on/off controls
restore the original failure. The empty TikTok chart's labels, baseline and grid
also become upright only with the correction. Populated charts remain untested.
The MSAA diagnostic requests four samples and stays black in both states despite
no GL error; its actual sample count and root cause remain unverified. Runtime trials
used private process pages; persistent environment update/reboot remain untested.

**Descriptor, `dyld-cfw-metal_vertex_id_format` (row 32).** Resolve Metal's
image-local `PipelineLibrarySerializer::serializeVertexDescriptor` and format
getter; prove the unique wire-property-1 write from decoded operands/control
flow. A 32-byte trampoline converts only private ID formats 43/44 to UInt
(36) at that write, after guest shader variant generation. Original descriptors,
AIR and other formats remain intact. Private format 43 reproduced the host
`CloneAttributeDescriptor` crash; the same AIR with UInt compiled successfully.

**Restart, `dyld-cfw-gles_primitive_restart` (row 33).** Resolve
`gldRenderVertexArray` and `updateRenderPrimitiveRestart`; derive state fields
from the decoded updater. A 68-byte entry trampoline returns zero only for
disabled indexed line/triangle strips, selecting GLEngine's existing primitive
expansion, which retains vertex/instance IDs in a nonindexed draw. Other draws
keep their normal path. All affected strips pay CPU copying cost. Dependencies
are command suppression (row 30) and ID-format repair (row 32); removing only
the unsupported command leaves Metal's maximum-index restart active.

The installer checks this patch on the cache as it comes from the cryptex, and
writes it after the X1 instructions of the cache are lowered. On iPhone19,4 the
entry of `gldRenderVertexArray` is therefore `pacibsppc` in the check and
`pacibsp` in the write. Until 2026-12-25 the check refused that entry
("unfamiliar ABI/prologue") and the patch was left out. The finder now accepts
an entry that signs with its address as well. Such an entry cannot be moved: the
trampoline runs the displaced instruction at another address, where the
signature does not match on return. The write refuses it, and so does the check
when nothing lowers the cache before the write, that is with
`dyld-cfw-arm64e_x1_cache` off or on a Mac that runs arm64e.x1 itself. The patch
is then reported as missed and an update goes on.

**Points, `dyld-cfw-gles_point_draw` (row 34).** Recover full next-symbol
function bounds and context fields from `setRenderPipeline`. Replace three
point-size bit-7 `TBZ` guards in `gldRenderVertexArray` and one in
`gldEndPrimitiveBuffer` with NOPs; preserve point-mode, pipeline, buffer and
other gates. The indexed path must prove the exact NUL-terminated draw selector
in `beginRenderPass`, encoder/selector arguments to `methodForSelector:`,
returned IMP store and use of the recovered encoder/IMP slots. Validate all
four sites before writing. PV's inherited pipeline-flags method returns zero;
no global reflection flags are fabricated to compensate.

**Identity, `system-paravirt_gpu-cfw-compiler_cache` (row 35).** Reveal
`setupCompiler` through relative Objective-C metadata, then verify imported
SHA-256 Init/Update/Update/Final dataflow, both eight-byte date/time inputs and
use of the digest as `cacheUUID`. Decoded code references to both literals
must be exclusive to these inputs. Replace only their 16 bytes with base64 of
the installed plugin's first 12 SHA-256 bytes (96 identity bits), preserving
terminators; validate and read back both writes. The installer hashes the
actual plugin after refresh, composes selected driver patches from one pristine
backup and signs the result. Opt-out restores the original seed while retaining
other selected driver changes.

**Reuse, `dyld-cfw-metal_cache_reuse_key` (row 36).** Row 29's original
interpretation was incomplete: `FS_CACHE_REUSE_ON_REBOOT=1` skips the 32-byte
key check as well as the 64-byte boot/system-stamp check. In `libCoreFSCache`,
follow the environment branch and both comparisons; prove the recovered
skip-boot flag's complete lifetime, semantic uses and callee-save restoration.
Redirect only the reuse-enabled branch through an eight-byte trampoline that
sets the flag to one and resumes at the existing key comparison after its
normal assignment. A mismatched key rejects the cache; a matching key skips
only the boot comparison. The no-reuse path is unchanged. This and row 35
invalidate stale compiler output without deleting application caches.

All four DSC patches snapshot code/hash bytes, re-attest changed pages and
capture undo before publication. Trampolines require verified unused executable
header padding. Unsupported shapes and occupied space are refused. Failed
writes are restored and read back; failed restoration retains recovery records
and reports possible partial modification. Actual 23G90 point and cache-reuse
apply/repeat/undo checks each restore all 85 files exactly; repeats change
neither bytes nor undo records. Points change four instructions and one page
hash; reuse changes one branch, an eight-byte cave and two page hashes.

Selection preflight rejects compiler identity plus cross-boot reuse without
key validation, exiting 64 before disk attachment or mutation. Installation
also verifies that key validation actually applied before any plugin refresh,
requires a private APFS clone of `Disk.img`, and discards it if identity patching
fails. Host tests cover the applied-key dependency and failure handling;
clone-discard paths were not exercised through injected VM failures.

Retained tests cover malformed discovery, exact identity writes, same/different
plugin replay, rollback and selection/dependency guards. Generated ARM64 executes
192 restart draw/state combinations; cache tests validate the production
trampoline and semantic discovery in a `verify_list_file` fixture. AIR tests
cover ES1 metadata and GLES-only point-coordinate adaptation, preserving unrelated
inputs and rejecting malformed ones. Development builds were tested on iOS
26.6.2 (23G90)/cloudOS 26.4 (23E5207q), macOS 26.6.2 (25G83, Apple M5 Max).
See [GPU research](../Guest/gpu_acceleration/opengl-es.md#native-gles-semantics) for the
failure controls, historical installed-VM results, replay procedure and limits.

service. With primitive restart no longer sent, an OpenGL ES 2 strip that draws
vertex 65535 is cut there.
