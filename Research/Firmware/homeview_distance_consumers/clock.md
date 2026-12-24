[HomeView distance: native UI consumers](../homeview_distance_consumers.md)

# Ambient clock and artifacts

## Ambient clock versus app presentation: bounded follow-up

The follow-up question was why a purple fullscreen clock remained visible
after app launch requests, with environment displayStyle=standard and
backlight=ActiveOn. Those environment values do not themselves establish
which Sandwich slice or app scene is foreground. Static investigation did
not prove that the clock was an intentionally modal overlay, nor that another
app had reached foreground presentation.

Rushmore.app's Swift entry point delegates its entire Scene body to
`RushmoreFramework.Rushmore.bootstrap`. Charcuterie owns the relevant shell
presentation layer: SandwichViewModel has separate ambient, app drawer,
app-switcher, live activity, Buddy and Campo slice view models, an
AppPresentationStateSource and a SystemUIVisibilitySource. Native
AmbientContentViewModel holds a SandwichSceneViewModel and tracks editing
and ActiveFacePortalInfo. AppDrawerPresentationGate separately contains a
gesture-suppression AssertableCondition and pro-installer settings. These
fields identify the state boundaries worth inspecting; their declarations
alone do not establish the live state or a blocked gate.

Charcuterie contains native bottom-edge/home-affordance machinery, including
ScreenEdgePanThresholdGesture, onBarSwipeDismiss and home navigation. A
specific localized `Swipe up to begin` at `0x2516ee964` is explicitly commented
as text above the home affordance **at the end of setup** (`0x2516ee9bc`). It
must not be cited as proof that swiping dismisses every ambient clock state.

SandwichViewModel's path `0x25176f0d4` queues a task named
`SandwichViewModel.dismissAmbient` (`0x25176f594`). Async continuation
`0x2517720e8` logs `Dismissing ambient`; continuation `0x2517722a0` retrieves
the ambient view model and passes `BreadBoardUIServices.DismissalScope.all`
into `0x25164208c`. This establishes a native dismissal request, not that the
clock slice disappears: its exact effect can include dismissing ambient
editing/presentation state. A normal tap/swipe/Home route to remove the
specific observed clock was not recovered in this bounded pass.
REA `ev_650ac0c43d6e65a0443eb17cecab7421970ec61c2fb4848157acd7548dff293a`.

The pass stopped when the parent live investigation reproduced a fresh Metal
shader-library lookup failure under BreadBoard's exact installed entitlements
and mobile identity (MTLLibraryErrorDomain3, sandbox restriction; cache
extension failures EPERM). That is parent-reported runtime evidence, not an
execution observed in this static pass. It provides a concrete failure to
resolve before interpreting unresponsive gestures as presentation policy.
No guest changes, patch changes or gesture injection were performed here.

## Artifacts and reproducibility

All addresses are unslid documentation for this exact donor, not patch offsets.
Scratch extracts and symbol/disassembly inventories are under
`/tmp/homeview-transport`; existing BBF extract is `/tmp/homeview-extract`.

| Artifact | SHA-256 |
| --- | --- |
| BreadBoardFramework | `f3336f3e9aade1bdfb02fcb50a10880f42c26f892119f635a29aa9e97573bd93` |
| BreadBoardUIServices | `89d22bccece1b8fc75337836424a52fae608a7bd633d0d41e78941ad594a3678` |
| PebbleUI | `ea34b6e75b9f3e98654fd236b32ba130a579c7af8bd621baada56dfbdee1e158` |
| PebbleSettingsApp | `6077a6af81c1c395996bf84bb54f4743c30fdb7e6e1d97c76a76b54e3add97ca` |
| Music | `52d6517e4e2bed003a3b52ee18306fedb68d6574355859e898958b611e49f46f` |
| Reminders | `5e7afe073ee50b56c2f7915370e25e58b65318c76996939bd25b907ad207202a` |
| Alarms | `20113596071b51fe3480e65639513c37ce2c85cd6d4d85b41c81cf4854f5f3ee` |
| Timers | `895324d2cb1aa299efb4cdf3fa60c2c5c890c39f859ebd185c3606697a52c494` |
| RushmoreFramework | `96c034371acd6307f4bbd922246b2af8e89f4591ab6711dda48a6c0e2ca85a6f` |
| Charcuterie | `802943feb5520ab2fe09f70e4647424b432a42737f1df8f1d71aaf0310fed72c` |
| BreadBoardFramework.asm | `d07d314452902870b227c85188aca845c9cc18b83c81c5748b3b6fcc426652bf` |
| BreadBoardUIServices.asm | `eced1d01280e0fc2c96827cfecb4c232d1c487045925fce02ba7f353081d3c53` |
| PebbleUI.asm | `3850bb573c057c417f7221f5ad7934f7282973c1fa44874635fcb537fc084d81` |
| Charcuterie.asm | `8acc032817b690a2f0d80d398bf3253d7f489b19affbab3b4e674695f8a57a85` |
| Charcuterie-swift.txt | `f523ab74a7dd2af6a6f80b7adafbdaf05f53fe000eeb9643b6f8faaeabd60768` |

REA snapshots: `bbuis-consumers.snapshot.json`,
`pebbleui-consumers.snapshot.json`, `settings-consumers.snapshot.json`,
`music-consumers.snapshot.json`, `rushmore-consumers.snapshot.json`,
`bbf-consumers.snapshot.json`, `reminders-consumers.snapshot.json`,
`alarms-consumers.snapshot.json`, `timers-consumers.snapshot.json`, and
`charcuterie-ambient.snapshot.json` in that
scratch directory. Matching snapshots retain the function dossiers and their
inline evidence. Static Swift pseudocode can lose arguments and optional tags;
the payload and optional-content conclusions above were checked against ARM64
stores/branches, not pseudocode alone. This investigation leaves exact clock
consumers, all app-specific feature prerequisites and live trait delivery
unresolved.
