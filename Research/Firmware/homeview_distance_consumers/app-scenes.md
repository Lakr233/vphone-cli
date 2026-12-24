[HomeView distance: native UI consumers](../homeview_distance_consumers.md)

# Follow-up: ordinary app scenes explicitly latch Far reductions

The parent reported a native UIKit probe with environment Far→Near→Far
(0→2→0). The app's FBS settings, UIWindowScene and view received 0 then 2 while
foreground; the final 0 arrived only when foreground became false. This pass
found the actual shell assignment and the matching synchronous policy.

Charcuterie's SceneDefinitionResolver function `0x2519a1adc` reads
SceneDescriptor.presentation and obtains its enum case at `0x2519a1db8`.
Its metadata accessor `0x2519abe50` names nominal descriptor `0x251ab3cf4`;
that descriptor's relative name points to `ScenePresentation` at
`0x251a9d850`. Its three payload-case records in field descriptor
`0x251af4dfc` name `app`, `system`, `placeholder`, in order, at
`0x251ae8d81`, `0x251ae8d85`, `0x251ae8d8c`. Thus these are ScenePresentation
tags, not SceneLifespan tags.

The resolver branches at `0x2519a1dd0`/`0x2519a1dd8`: app (tag 0) and
placeholder (tag 2) select **UpdateBehavior.latching** via the exported case
at `0x2519a1e5c`; system (tag 1) selects **primaryOnly** at `0x2519a1de0`.
It stores this chosen behavior into BaseSceneModifier. The modifier's native
configuration method `0x2519a331c` obtains the scene's
BBSUILevelOfDetail.SceneExtension.HostComponent, copies that behavior, and
calls its actual **updateBehavior setter at `0x2519a34a0`**. This establishes
ordinary app policy beyond the HostComponent's primaryOnly initializer default.
A separate LiveActivity modifier explicitly sets
primaryWithPrecedingSecondary at `0x2519a4d74`.

The previously traced latching method `0x25137ffbc` checks behavior tag 2,
gets mutableSettings and its isForeground flag (`0x251380188`), and compares
the proposed LOD against previousSettings.bbsui_levelOfDetail at
`0x2513801d0`. An equal/increased value follows the normal update path. A
foreground reduction follows `Staging level of detail`, saves the proposed
value in a staged optional (`0x2513806cc`–`0x2513806d4`), and writes the previous
LOD back into outgoing settings (`0x2513806dc`–`0x2513807d4`).

The separate foreground-diff method `0x251380848` reads previous and current
isForeground. **Previous true and current false** at
`0x251380b84`/`0x251380b8c` calls `0x251380cc8` at `0x251380b94`. That method
writes the staged value through the native set-bbsui_levelOfDetail selector
at `0x251380fe4`, then clears the staged optional. No timer, idle interval or
delay queue occurs in these branches. The parent's probe observation matches
the shell's app policy; this static pass did not independently inspect the
probe's live SceneDescriptor or observe its execution.

Practical implication: increasing detail (Near) can update an ordinary active
app immediately, while reducing it (Far) can wait until that app goes to the
background. Reopening the app then tests the Far layout. System scenes and
Live Activities have different explicitly selected policies; the ordinary
app result must not be generalized to all screens.

No REA session or guest changes were needed. The complete hashed Charcuterie
and BreadBoardUIServices assembly inventories above contain these sites;
bounded excerpts under `/tmp/homeview-transport` are:

| Artifact | SHA-256 |
| --- | --- |
| charcuterie-scene-lod-policy.asm | `97ee2ad5550bd6ebe183f5331a30e3d1da507b23a842252fe1326ce1fb0e5040` |
| charcuterie-scene-lod-assignment.asm | `7e285543ec902f9028a2f12b0637bd7e72af341bd3fcbb6710e0aa1461bb7f80` |
| bbsui-lod-latching-and-foreground.asm | `e82b71fb85b41eb923580ad3a22cf917e996e560c6b37c8c5fa9f3ef5dfdc08c` |
