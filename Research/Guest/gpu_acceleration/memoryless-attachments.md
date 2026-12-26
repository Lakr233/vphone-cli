[GPU Acceleration in the Guest](../gpu_acceleration.md)

# Memoryless attachments read before they are written

Switching tabs in a tab bar drew opaque black blocks over the icon under the
selection lens. In the Phone app they showed in single frames while the lens
moved; in tab bars that keep the lens's last frame on screen, a block could
stay until the next redraw (2 to 7 of 12 taps). Measured on 2026-12-25: Apple
M2, macOS 27.3.1 (26C91), iPhone17,3 guest on iOS 26.6.2 (23G90) with the
cloudOS 26.4 driver (`CFBundleVersion` 64.4.4), vphone 3.4.2 guest
environment.

The same moment of a Phone tab switch, before and after the change below
(bottom 360 rows of the guest framebuffer, read in `backboardd` as the frame
completed; values above 1.0 clamped):

![Phone tab bar, lens over Keypad, black block](../Evidence/tab_bar_memoryless_before_20261225.png)

![Phone tab bar, lens over Keypad, after the change](../Evidence/tab_bar_memoryless_after_20261225.png)

The blocks were in the guest's scanout but not in a `screen.screenshot`
re-render, and the host Metal validation layer reported nothing.

## Cause

Core Animation's offscreen passes in `backboardd` carry a second color
attachment, a memoryless texture labelled
`com.apple.coreanimation.memoryless-texture` with `MTLLoadActionDontCare`,
and use it as a mask within the pass: a draw such as
`PRGhAXm_A2S1Xhfcu` writes it and a later draw such as
`PRGhABsovXm_TimgA2S1Xhfcu_IsrcM0` reads it by framebuffer fetch. Some of those
reads land on pixels that no draw of the pass wrote, so they return whatever
the tile memory held. Under the paravirtual GPU that is sometimes a NaN half
float.

In the traced tab bar the chain was:

1. The tab bar's offscreen texture (`ImageOffscreen`, 904x188 RGBA16Float, in
   an `MTLHeap`) came out of its first pass with NaN pixels (291 in the traced
   case) forming 1-pixel outlines around the icons.
2. The selection lens captures its backdrop from that texture at a quarter of
   its size (`ImageCaptureBackdrop`, 58x42, shader `Tds4`). The outline came
   along: 20 to 58 NaN pixels in the capture of each bad frame.
3. The blur into `surface` (70x54) spread them to 110 to 340 pixels.
4. The lens filter (`ImageFilterBackdrop`) turned them into opaque black,
   520 to 780 of its roughly 2400 pixels, and the lens drew that over the icon.

All 8 traced frames with a block had NaN in the capture; 45 of the 52 frames
without one had none.

## Method

A tracer `dlopen`ed into `backboardd` with `debugserver` logged every render
pass with its attachments, pipeline labels, bound textures and draws, and the
heap allocations and `makeAliasable` calls between them. After every pass it
encoded a compute kernel that counted NaN and infinite pixels in the pass's
color target and their bounding box, and copied the small lens textures out
whole. A flag file turned each candidate change on or off in the same process.
For the Phone app, a smaller library counted near-black pixels around each tab
icon in every frame Core Animation rendered into the framebuffer.

Switching the memoryless attachments from DontCare to Clear (nothing else)
took the blocks that stayed from 4 and 7 in 12 taps to 0, 0 and 0, and the
traced passes from 83 NaN-bearing color targets to none, with tab-bar pixels
identical to those of good frames.

## Ruled out

- Skipping the lens filter's draw that reads its destination
  (`Tc3sA2Xhfcu_Idst`, 1530 draws skipped over two rounds): blocks in 5 and 7
  of 12 taps.
- Heap layout: `heapTextureSizeAndAlignWithDescriptor:` gives the same size on
  the guest's paravirtual device and on the host's M2 for every shape Core
  Animation allocates, including mip chains and usage `0x10005`; the guest
  value is never smaller.
- Early completion: a command buffer whose last command writes a marker after
  90 ms of fragment work never reported completion before the marker was
  visible (12 of 12).
- Ordering: a fence around every encoder (6 and 6 of 12), and holding back
  `makeAliasable` until the command buffer completed (7 of 12).
- `allowGPUOptimizedContents = NO` on heap textures (4 and 2 of 12),
  Reduce Transparency, and a private texture in place of the memoryless one
  with its DontCare load kept (5 of 12).

## Not established

Allocating Core Animation's heap textures as device textures instead also hid
the blocks (0 of 12 three times), and moving only the tab-bar-sized ones
(w 700 to 1100, h 150 to 200) nearly did (1 and 0 of 12). Both change what the
GPU ran before the pass and so what its tile memory held, but this was not
measured. Why real iPhones do not show the blocks was not examined either.

## The shim

`VPhoneGuestComponents/SystemHook/VPhoneParavirtMemoryless.c`, in every
process that loads SystemHook:

- `vpInstallParavirtMemorylessClear()` replaces
  `-[AppleParavirtCommandBuffer renderCommandEncoderWithDescriptor:]` and
  `-parallelRenderCommandEncoderWithDescriptor:`, which the driver defines on
  that class itself. A driver that only inherits them is left alone.
- For the call, each color attachment whose texture is memoryless and whose
  load action is DontCare gets `MTLLoadActionClear` with a zero clear color;
  after the driver returns, the caller's load action and clear color are put
  back, so a descriptor the caller reuses is unchanged.
- DontCare allows any initial contents, so Clear is one valid choice of it,
  and on a tile-based GPU clearing a memoryless attachment moves no memory.
  Scanning the eight color attachments and switching one costs about 0.4 us
  per pass on the M2 host; Core Animation runs 3000 to 4000 passes a second
  while animating.
- It installs the way `VPhoneParavirtEncoder.c` does
  ([Leaf encoder `endEncoding`](end-encoding.md)): runtime functions through
  `dlsym`, a hook on `-[_MTLDevice init]`, and an add-image callback only for
  a Metal that loads later. It is not installed on guests that use the iOS 17
  GPU transport.

## Measured

- Host unit test (`make -C VPhoneGuestComponents test-paravirt-memoryless`,
  ASan/UBSan): a mock driver loaded after installation gets both factories
  replaced when `AppleParavirtDevice` initializes; the factory sees Clear and a
  zero color on the memoryless DontCare attachment only, the caller's
  descriptor is unchanged afterwards, a nil descriptor passes through, a
  second installation does not wrap twice, and another class's factory keeps
  DontCare. With installation disabled the test fails.
- Guest above, SystemHook installed with `environment.install` and
  `backboardd` restarted: a probe that loads the installed SystemHook finds
  both factory IMPs in `/usr/lib/SystemHook-vphone.dylib`, and its pass with a
  memoryless DontCare attachment completes with status 4 and no error.
- Phone app, 18 tab switches each: with the SystemHook this replaces, 6 of
  1816 frames had a black block (up to 5179 black pixels around one icon);
  with the new one, none of 2045.
- A tab bar whose block stays, 12 taps per round, a screenshot 1.2 s after
  each: 0 of 12 in four rounds with the new SystemHook; the one it replaced,
  put back the same way, gave 5 and 7 of 12.
