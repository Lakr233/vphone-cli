[GPU Acceleration in the Guest](../gpu_acceleration.md)

# Leaf Encoder `endEncoding`

Chinese App Store games embedding ByteDance's `UnionOpenPlatform.framework`
(`com.zxgn.UnionOpenPlatformDynamic`, Game Replay / Douyin Open Platform) hung
at startup with 100% CPU on `UnityGfxDeviceWorker` until FrontBoard's
`scene-create` watchdog terminated the app after ~19 s (`0x8badf00d`). Observed
on 2026-12-01 in Subway Surfers CN (`com.kiloo.subwaysurf.cn` 7.08.0) on
`ipad-mini` (iOS 27.0.1 `24A446`, cloudOS 26.4 `23E5207q`); the international
version (without `UnionOpenPlatform`) ran without issue.

## Why

`+[NSObject(MTLSwizzle) load]` in `UnionOpenPlatform` (`0x25bec`) swizzles
`blitCommandEncoder` on the concrete command-buffer class. On the first
`blitCommandEncoder` call, `swizzled_blitCommandEncoder` (`0x261e4`) runs a
`dispatch_once` block (`0x262e4`) to swizzle `-endEncoding` on the returned blit
encoder:

```objc
GMRecordMetalMethodSwizzle(
    [blitEncoder class],            // origClass   = AppleParavirtBlitCommandEncoder
    @selector(endEncoding),         // origSel
    [self class],                   // swizzleClass = AppleParavirtCommandBuffer (bug)
    @selector(swizzled_endEncoding) // swizzleSel
);
```

Because `self` inside `swizzled_blitCommandEncoder` is the command buffer
instance rather than `NSObject`, `swizzleClass` is the command-buffer class.
`_GMRecordMetalMethodSwizzle` (`0x25f5c`) uses the standard `class_addMethod` /
`class_replaceMethod` / `method_exchangeImplementations` pattern:

- **Real Apple AGX GPUs** (verified on Apple M5 Pro): every leaf encoder class
  (`AGXG17XFamilyBlitContext`, `AGXG17XFamilyRenderContext`,
  `AGXG17XFamilyComputeContext`) directly implements `-endEncoding`. So
  `class_addMethod` returns `NO` and `method_exchangeImplementations` mutates
  `NSObject`'s inherited `swizzled_endEncoding` `Method` in place, masking the
  wrong `swizzleClass`.
- **Paravirtual GPU (`AppleParavirtGPUMetalIOGPUFamily`)**:
  `-[AppleParavirtCommandBuffer blitCommandEncoder]` (`0x1fe6c`) allocates
  `AppleParavirtBlitCommandEncoder` (`0x6c5a0`), which directly implements only
  `synchronizeResource:` and `synchronizeTexture:slice:level:`. Its superclass
  `PGSerializerBlitCommandEncoder` (`0x6c528`) does not implement `-endEncoding`
  either; `-endEncoding` lives two levels up on `PGSerializerCommandEncoder`
  (`0x6c1b8`, `0x18844`). The same gap exists on
  `AppleParavirtRenderCommandEncoder` and
  `AppleParavirtParallelRenderCommandEncoder`.

On the paravirtual GPU `class_addMethod` returns `YES`, so
`class_replaceMethod` installs the original `endEncoding` IMP onto
`AppleParavirtCommandBuffer` (an unrelated sibling class) while leaving
`NSObject`'s `swizzled_endEncoding` (`0x26348`) untouched. The first
`[blitEncoder endEncoding]` enters `swizzled_endEncoding`, calls
`-[GMRecordManager hasEndEncoding:]` (`0x26384`, returning immediately when not
recording), and tail-calls `[self swizzled_endEncoding]` (`0x263a4`, `b objc_msgSend`).
Because `AppleParavirtBlitCommandEncoder` does not inherit from
`AppleParavirtCommandBuffer`, the lookup falls back to `NSObject` and loops
forever with zero stack growth (captured at `UnionOpenPlatform + 0x26388` with
15.67 s user CPU in `cn-2026-12-01-205827.ips`).

## The shim

`VPhoneGuestComponents/SystemHook/VPhoneParavirtEncoder.c` mirrors AGX's leaf
method layout in every Objective-C process:

- `vpInstallParavirtEncoderEndEncoding()` resolves the Objective-C runtime
  symbols dynamically (keeping `SystemHook-vphone.dylib` free of a `-lobjc`
  link dependency), hooks `-[_MTLDevice init]` (guarded to `_MTLDevice`'s own
  implementation), and falls back to `_dyld_register_func_for_add_image` only if
  `Metal.framework` is not yet mapped.
- `dyld4` fires add-image callbacks before `libobjc` maps the new image's
  classes, so hooking `-[_MTLDevice init]` runs right after `dlopen` maps
  `AppleParavirtGPUMetalIOGPUFamily` when Metal instantiates
  `AppleParavirtDevice`, before `MTLCreateSystemDefaultDevice()` returns.
- For `AppleParavirtBlitCommandEncoder`, `AppleParavirtRenderCommandEncoder`,
  and `AppleParavirtParallelRenderCommandEncoder`, `class_addMethod` installs a
  direct `-endEncoding` method that forwards via `objc_msgSendSuper` to each
  class's superclass (`PGSerializer*`). If a future driver already defines
  `-endEncoding` directly on the leaf class, `class_addMethod` is a no-op.

## Measured

- Host unit test (`make -C VPhoneGuestComponents test-paravirt-encoder`,
  ASan/UBSan): reproduces infinite recursion without the shim, then lazily
  `dlopen`s a mock driver against macOS `Metal.framework`'s `_MTLDevice`,
  verifies all three leaf classes gain direct `-endEncoding` during
  `AppleParavirtDevice` initialization, verifies subclass forwarding, and
  verifies `UnionOpenPlatform`'s exact swizzle completes with one hook call and
  one superclass call.
- Live guest verification on `ipad-mini` (iOS 27.0.1 `24A446`, cloudOS 26.4
  `23E5207q`, bundle `2.19.0-local.1a88244b`):
  - `arm64e` Metal probe confirmed all three `AppleParavirt*CommandEncoder`
    classes report direct `-endEncoding: YES`, `class_addMethod` returns `NO`
    (`didAdd=0`), and both blit and render command buffers complete with
    `MTLCommandBufferStatusCompleted` (`status=4`, `error=nil`).
  - `arm64` probe `dlopen`ing the unmodified `UnionOpenPlatform.framework`
    (plus `BDAudioRecord` / `BDAudioRecordResolver`) extracted from
    `com.kiloo.subwaysurf.cn` 7.08.0 completed a real `copyFromBuffer:toBuffer:`
    blit copy (`match=1`), a render pass, and a parallel render pass with
    `status=4`, `error=nil`, and exit status 0.
