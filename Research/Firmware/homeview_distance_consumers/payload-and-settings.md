[HomeView distance: native UI consumers](../homeview_distance_consumers.md)

# Payload and scene settings

## Findings that affect the live test

- The environment override publishes the requested value as **primary detail**,
  with secondary detail absent. It does not leave the physical source as
  primary and place the simulated value in secondary. See the typed payload
  trace below.
- Settings deliberately pins its navigation content to increased detail
  (Near). Its unchanged appearance is expected, even when the system override
  and scene trait change.
- Music has concrete controls gated by increased detail: product-page More
  and Back/Close buttons. Far should remove these; Near should restore them,
  provided the product page exists and receives the trait.
- PebbleUI contains actual changes to fonts and label geometry. LOD is not a
  promise that every screen, wallpaper or clock must visibly change.
- The bridge's native trait default is decreased detail (0). If its scene
  component is absent or fails to supply an override, a view can remain Far
  despite a successful environment service readback.

The parent live investigation independently reported environment readbacks
0/2, Aggregator applying overrides 0/2, and FrontBoard settings propagation.
Those reports narrow the remaining boundary to the target scene/trait/view,
but do not prove the value in each client's actual view environment. The
purple fullscreen clock's specific LOD consumer has not been established here.

## Typed payload: override really becomes primary

BreadBoardFramework `LevelOfDetail.Aggregator` apply at `0x250f7f3ec` stores the
requested integer at object+0x98 and an optional-present tag 0 at +0xa0
(`0x250f7f578`, `0x250f7f57c`), then calls publication `0x250f7f7a0`.

Publication tests that tag at `0x250f7f960`:

| State | Arguments passed to native Update initializer | Result |
| --- | --- | --- |
| No environment override (tag 1) | x0/x1 from source fields +0x80/+0x88; w2 from +0x90, call `0x250f7f97c` | Original source primary and optional secondary |
| Override present (tag 0) | x0=requested value from +0x98, x1=0, w2=1, call `0x250f7fb78` | Requested primary, secondary=nil |

The latter logs `Publishing level of detail override`. Both paths yield the
constructed payload through `CurrentValuePublisher.yield` at `0x250f7fdb4`.
This is a typed payload trace, beyond the environment service's effective
readback.

The initializer is not inferred from register convention alone:
BreadBoardUIServices `Update.init(_:secondary:)` at `0x251381b44` stores x0/x1
at payload+0/+8 and w2 at +0x10. `Update.primary` at `0x251381b30` reads +0;
`Update.secondary` at `0x251381b38` reads +8 and its optional tag at +0x10.

REA apply `ev_345edfb03842da17a28f42f5fd81191b5427b29785c570b669213a0fc870d3ac`;
publication `ev_d193071912a154f510ae994150ffd46d64580570b10ac36a749b2341d7a38958`.

## Scene settings to UIKit and SwiftUI

1. BBF scene configuration at `0x2510b48cc` configures the scene's
   `BBSUILevelOfDetail.SceneExtension.HostComponent` with its Aggregator.
   DisplayStyle is configured separately later in this setup path.
2. BBUI's async consumer (`0x25137e5fc`, continuation `0x25137ead0`) consumes
   `Publishing.UpdateSequence`. It calls update handler `0x25137f16c`, then
   `0x25137f49c` inside the scene update transaction.
3. `0x25137f49c` writes `bbsui_levelOfDetail` from Update.primary, writes the
   optional secondary into `bbsui_levelOfDetailOverride`, and sets
   `bbsui_levelOfDetailOverridden` according to secondary presence. Its useful
   diagnostic is `Applied update {primary=..., override=..., overriden=...}`.
4. `SceneSettingsDiffAction._performActionsForUIScene...` at `0x25138273c`
   checks the primary-detail diff. Its registered callback `0x2513830e8` →
   `0x251382b68` calls UIWindowScene `_componentDidUpdateTraitOverrides:`.
5. `WindowSceneComponent._traitOverrides` (`0x251382d14` → `0x251382dc4`)
   reads `UIScene._FBSScene.settings`, gets **primary** detail with
   `0x25137dd58`, and constructs a UITraitCollection containing
   `BBSUILevelOfDetailTrait`. This getter does not substitute the secondary
   scene field.
6. Both `UITraitCollection.bbsui_levelOfDetail` (`0x2513821e8`) and legacy
   `.levelOfDetail` (`0x2513826dc`) read the same trait definition. Its Swift
   and ObjC defaults (`0x251382160`, `0x251382368`) both return **0**.
7. PebbleUI `EnvironmentValues.levelOfDetail` (`0x255a0c04c`) is a SwiftUI
   `UITraitBridgedEnvironmentKey`. Bridge `0x255a0c94c` reads the native
   `bbsui_levelOfDetail` getter and maps 0/1/2 directly to
   decreased/standard/increased. `foregroundAmount` is an alias of this key.

For an Objective-C runtime observer, these UITraitCollection convenience
getters are Swift-only extensions, not Objective-C selectors. Read the native
`BBSUILevelOfDetailTrait` class with UIKit's public `valueForNSIntegerTrait:`.
The native Swift and Objective-C trait definitions share identifier
`com.apple.breadboard.level-of-detail` (`0x251382168`, `0x2513821a8` and the
Objective-C bridge around `0x251382368`). UIKit's SDK `UITraitDefinition`
documentation explicitly specifies that the identifier maps Swift and
Objective-C definitions to the same data. An unavailable convenience selector
must be reported as unavailable, never interpreted as detail zero.

The client scene extension's `setScene:` (`0x25138133c`) lazily registers this
window component via `0x2513cc4e0` and UIScene
`_registerSceneComponentClass:withKey:predicate:`. The traced registration
predicate checks the scene's component by key (`0x2513c1820`). No second
internal-install check was found in these traced registration/trait methods;
that is a bounded observation, not proof that all framework startup paths are
unconditional.

Useful REA evidence:

| Claim | Evidence ID |
| --- | --- |
| Host stream consumes native updates | `ev_82afea7b634d890465293c1e8218002bd12e642c29e7342f6338e6a3b29f1814` |
| Scene writer and applied-update log | `ev_d687fdc0ecb853ea3e936393d4952aecbbf1b5bd687fa2ef3cc1a14c98c4fb1a` |
| Client diff callback | `ev_affe72d38e8e701d1a001a1d0937009dcf59f71b0b2132e32e113eb9aa8e4af6` |
| Window trait collection construction | `ev_e51986f222aae464142e63e129382588cdacdf9f48dba1ab1b16d5b2c70b4093` |
| Notify UIKit of changed trait overrides | `ev_a493e2bae136e620f70692f9266ef7b9d753e93d976276f4f6c416d78f41dda3` |
| SwiftUI bridge | `ev_984d6ac92ba721639ddcebfb21cf75cd31eab8a5482886e1f4aa95469d553a4b` |
| Trait default 0 | `ev_92905653b784385b58688e90be9ff54c3d121604ee1a752ed3cc8e65759b3c9b` |
