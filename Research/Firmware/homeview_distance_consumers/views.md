[HomeView distance: native UI consumers](../homeview_distance_consumers.md)

# View branches and updates

## Concrete view branches

### Settings is pinned Near

PebbleSettingsApp `SettingsHostView` body (`0x10012007c`) creates a
NavigationStack and partialPrivilegeBlockingView, then calls
`View.overrideLevelOfDetail(.increased)` at `0x100120c10`, followed by
`.pebble()`. The override covers this navigation content, not merely one label.
The body contains the source-file marker
`PebbleSettingsApp/SettingsHostView.swift`.

REA `ev_e3e96a4af58879cb4248da42fb56207b40ddac50938cb1054488c3b77590a509`.

### Music product-page controls

Music body/helper `0x1000759e8` creates a bordered More menu, wraps it with
`requiredLevelOfDetail(.increased)` at `0x10007600c`, then assigns accessibility
identifier `Music.productPage.moreButton` and label `More`. A second specialized
path `0x1001325e0` does the same at `0x100132c90`.

Helper `0x100139b94` constructs Back or Close according to its detail-page
presenter state, wraps the button with the same Near requirement at
`0x10013a300`, and assigns `Music.productPage.closeButton`.

REA `ev_c2ae83e41a97971a596e2047c1f247d1e7db2401d7a049d434c1adcd6d8dbb2b`,
`ev_d45bfeddafa1d2873edf8612fbc20419acd2034f2a3d4395e09d6e90d3948532`,
`ev_10ffdbbb4bc7297302124a38ff2c45689d1a045f18e92f07181fcd89de0f71b3`.

PebbleUI RequiredLevelOfDetailModifier's ViewModifier witness leads to body
`0x255a0ca70`. It reads the current Environment<LevelOfDetail> through
`0x255a7f6e4` and returns optional content absent when current detail is below
the stored requirement. For requirement2, current0/1 hides it and current2
keeps it. The optional discriminator stores distinguish absent from copied
content in the assembly; this is not just a naming inference.
REA `ev_3d6d18bc1227de773ba0f43427680db9c142566ca6ea48c2f24c96a79aa32b28`.

These targets require a loaded product/detail page. The Music sign-in or empty
library screen is not established as a comparable LOD test here.

### Offline app candidates and their prerequisites

Reminders' single direct required-detail call is `0x1002bda28` in helper
`0x1002bd504`: it wraps AddListView in `.requiredLevelOfDetail(.increased)`.
The native Swift associated type describes an account section containing
ForEach<ListView> followed by this required-detail AddListView. This is an
offline list-management target when an account section exists, but no-account
first-launch visibility has not been established.
REA `ev_2305be241bd627477192b9f4b78e33d9ac87e23b050fd28ec406ccfc046b6a42`.

Alarms' only direct required-detail call (`0x100025990`, helper `0x100025714`)
wraps a MobileTimerUISupport.AppLaunchButton in the Near requirement, then
sets accessibility identifier `launch-alarms-app`. This is an alarm activity
surface, not the app's empty list. Alarms' only explicit override
(`0x10004a1d4`) is scoped to the AlarmCell on/off Toggle, not the whole app:
helper `0x10004a42c` selects decreased detail for accessibility DynamicType
sizes, and otherwise copies its Environment<LevelOfDetail>. The app's
ContentView uses PebbleUI.floatingButton for its Add control and overlays
EmptyAlarmsView when the alarm collection and navigation path are empty.
Neither the empty overlay nor its Add button has yet been proved to branch
directly on LOD here. Do not manufacture a guaranteed first-launch visual
change from framework imports.
REA `ev_1f3169eb13501664c28018f9617fb8231b3a847d91c5a5abc255a4b5021293bc`,
`ev_3b2c20531059aca6290507024395418b79320dc7749de45d1b30f9cc102866e6`,
`ev_0b779e797cfed2a64f847f82dc6238ab7272169ca92ddc68a6c1c10d2bfd89f1`,
`ev_14d93c986e245e3f8396cb7bf66172760255bb4bbce9c6d9dca51116b05a29c9`.

### PebbleUI fonts and label geometry

`UIFont.pebblePreferredFont(forTextStyle:sizeCategory:levelOfDetail:)`
(`0x255a88cdc` → `0x255a88ce0`) branches at `0x255a89000` on detail<2.
Decreased and standard remap subheadline to title3, body and callout to title2,
and footnote to body before resolving the font. Increased retains the supplied
text style. This supports larger, less detailed typography at Far, not a global
framebuffer scaling effect.
REA `ev_d3ae6123df49b78d4c3d095841beee8a749aed6804958fccb125693bd0de0906`.

Native TitleAndIcon label body `0x255acf6f0` reads Environment<LevelOfDetail>
and chooses 16 versus22 and 8 versus12 geometry constants for increased versus
lower detail. TitleAndAccessory body `0x255acdf20` similarly selects gap8/12.
The label-layout helper `0x255ad0390` branches on detail before constructing
its frame constraints. These are actual layout branches; exact screen-space
dimensions also depend on the surrounding layout and explicit overrides.
REA `ev_5d1b1251f1e6baf419ea1490379736cb8fe9205ea5a17c074a8d76744f04d095`,
`ev_24e93619ba907ebca10277cd1b52e63a30d517757744b8efa4f6a867c685cc2d`,
`ev_a08ab43f60d2ffd1af956c54baec12e4526baa957c07422cd3ce9a0a30d3dd0b`.

SystemStatusBar body (`0x255a10bdc`) calls the preferred-font helper with an
explicit detail2 for at least one font request (`0x255a118bc`). That subview
cannot be assumed to resize from the scene trait.
REA `ev_77f7486ce0bf4a93387bd2f6d9513dea0d12f0c22baa95cc7cae48e9b5f0062f`.

### Timers fullscreen activity: strongest offline candidate

A local timer needs no Music catalog or reminder account. The target is its
**fullscreen activity**, whose TimerActivityView associated type selects
AnalogTimerView. The ordinary Timers DetailView is a configuration List and
is not this view. The empty DurationsGrid is not a proven equivalent test.

AnalogTimerView's metadata descriptor `0x10008ca48` names the type and its
native field inventory contains `_lod: Environment<LevelOfDetail>`. Its
appearance handler `0x10000fc68` and change handler `0x10000fe8c` compare
that environment value to `.increased`, updating the same observable
StylingModel boolean (keypath `0x100083080`, stored byte+0x4a). The following
consumers read that exact observed property:

| Consumer | Near (2) | Far/standard (0/1) |
| --- | --- | --- |
| Analog clock layout in `0x1000144c0` | max-width constraint230 | max-width constraint320 |
| Clock scaling in that body | 1 | 1.2 or approximately1.2857 according to remaining time |
| Uppercased timer label font | 22pt | 32pt |
| Bottom-bar toolbar (`0x1000100cc` → `0x10001029c`) | Constructed | Optional toolbar content absent |

The toolbar builder `0x100010738` identifies its Cancel and Pause/Resume
buttons as `cancel-timer`, `pause-timer`, and `resume-timer`. The layout and
font constants were verified in ARM64 conditional selections at
`0x100014dc4`–`0x100014dd4` and `0x1000152b8`–`0x1000152c8`; they are not
pseudocode argument guesses. Frame constraints can still be capped by the
available parent size.

REA appearance/change `ev_159a8e8eb1ebed0c1b3b3aa2d0a6c9d0462c186a49cd33fa54f7121d66bb96c2`,
`ev_50193668921fe6fabb651bf95cf51bcaad48f308f0de4955b8508ce34e19eb62`;
clock/label body `ev_987150c006681ff2249e5d8466de386d9a6d02256d445187ed7a13f9cf504f7f`;
toolbar `ev_bc2c1c9b14ac0d5dc95fcfa27b391b7a327bdebe5975ad474841d245d9e6a180`,
`ev_0c2cec4a888560119506529e19b6904de27cfa68d5ab84d7ff033d87678f99fe`;
button IDs `ev_f75f828415c74a54e6c8461f2ae634d32d0e9c7e7be535b0fea1e4e82bd56c44`.

Timers.Controls body `0x1000438c0` separately compares the inherited detail
to increased: button frames are54 at Near,66 otherwise. It wraps the first
button in `requiredLevelOfDetail(.increased)` at `0x100043d14`; first-button
helper `0x100043fb4` identifies it as Cancel (`cancel-timer`). Pause/Resume
helper is `0x100044414`. However, the app's one explicit override call
`0x100007324` pins a **Controls instance inside Platter** to increased detail.
Therefore the Platter form is not interchangeable with fullscreen analog
activity for this test.
REA `ev_6c94bcd21660c126fc5d9adf6f8726dcf798a154c1ffcafbe9643717e87e2f88`,
`ev_7fa1e88545ca96cd34387feeda0214882f8da62251a01189092bf8951e25387b`,
`ev_c94d82253a3443693d6c244c37606cef20e0f9bdf98148dded5da355004b1b92`.

Static suggested replay: create/start a temporary local timer, display its
fullscreen analog activity, compare Near/Far and the toolbar, then cancel the
temporary timer. This investigation did not perform that replay or establish
that fullscreen activity presentation is working in this VM.

## Update behavior, display style and bounded inventory

The scene HostComponent defaults to UpdateBehavior.primaryOnly (tag0).
primaryWithPrecedingSecondary is tag1; latching is tag2. Latching handler
`0x25137ffbc` stages a reduction while foreground, logging
`Staging level of detail`; it accepts increases and background updates.
Presence of this mechanism does not prove that a particular tested app is
configured to latch. The follow-up below establishes Charcuterie's actual
assignment for ordinary app scenes. No updateBehavior assignment occurs in
the local BBF scene configuration block around `0x2510b48cc`.
REA `ev_0cfba0a02a32d70be668e9805bd9a97c7d7e7e73b0a670da062e5bbcf3a42dfe`,
`ev_266e4d194cf56a03a57a3780310ebc93697e26d09a571e0c6ab9a4a0bb2060e9`.

LOD and DisplayStyle have separate native publisher/scene/trait paths. The
traced font, required-content and label branches read LOD, without reading
DisplayStyle in those decision blocks. A Near/Far simulation does not by itself
request another app, clock face, canvas or display style.

The generic PebbleModifier also has a prototype-settings override path:
closure `0x255a360cc` calls `0x255a90e64` (source marker
`PebbleUI/PrototypeSettings.swift`). That transform preserves inherited LOD
when its stored option is sentinel3 and replaces it for a non3 option. This
is a second possible local override, distinct from SettingsHostView's explicit
Near override. Its live option value was not inspected here.
REA `ev_46bc2d76ad5115ce18f10adb9dfad6a9c842d90378b9174b2f43b1edfbeb9d99`.

Bounded import inventory: Music, Reminders, Alarms and Timers directly import
EnvironmentValues.levelOfDetail and requiredLevelOfDetail. Alarms and Timers
also import explicit overrideLevelOfDetail; Timers' Platter scope is traced
above, while Alarms' complete override scopes remain untraced. Music and
Reminders have no direct overrideLevelOfDetail import in the
examined symbol tables. This does not rule out framework or inlined overrides.
PodcastsPebble has no direct LOD import in its examined table. RushmoreFramework
exports `rm_overrideLevelOfDetailIncreased` (`0x256d05824`), which calls the
PebbleUI increased override; its one in-framework caller `0x256ca0190` remains
unidentified. Do not generalize that helper to all Rushmore widgets.
REA for helper `ev_d308ae3d6704984028874ae568f412621292f250e5769a1251dfb010e3d0d448`.

The supplied FeatureFlags/Domain/BreadBoard.plist lists campoSlice, rushmore,
lantern, displayScale, canvasScalingJ310, appDrawer and other feature-complete
flags; it contains no explicitly LOD-named flag. These names do not prove a
runtime feature's availability or an LOD dependency.

Additional bounded plist inspection: PebbleUI declares only OpaqueSheetBlur;
Reminders declares ContextMenus, ModernEmphasis, SubtasksInSmartLists and
TimeZone. Rushmore declares Andromino, Monarch, SolariumPosters, StandByInfra,
StandByInfraEditing, StandByInfraGallery and Switcheroo; several carry a
DisclosureRequired identifier. No runtime enablement conclusion follows from
these declarations alone.

## Next runtime discriminator

Inspect the **same target scene** at these boundaries, retaining its scene ID:
publisher `Applied update` primary/secondary; FBSScene settings
`bbsui_levelOfDetail`; UIWindowScene trait `bbsui_levelOfDetail`; SwiftUI
EnvironmentValues.levelOfDetail; then a verified consumer such as Music's More
button. A primary0/2 but fixed UIKit trait implicates component registration or
trait invalidation. A changing UIKit trait but fixed SwiftUI environment points
to a local environment override or SwiftUI bridge; Settings already has a
proven override. If both change but the clock stays identical, the selected
clock is not yet a demonstrated LOD consumer. Foreground staging must be
checked per scene rather than assumed from the enum's existence.
