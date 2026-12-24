[tvOS 27.2 Setup input investigation](../tvos_27_setup_input.md)

# PineBoard routing and the diagnostic plan

## PineBoard's actual routing and activation gates

`-[PBHIDEventDeliveryManager _lock_enableNormalHIDEventDelivery]` installs
two BKS discrete-dispatch rules: a system predicate to `systemTarget`, and a
keyboard-focus predicate to `keyboardFocusTarget`. Both predicate constructors
explicitly clear `senderDescriptors`.

The keyboard-focus predicate removes the system press set, then adds
`[30, 31, 4, 0, 3, 1, 2, 32, 33]`. Select (4) and arrows (0–3) therefore
take the ordinary keyboard-focus route. The system predicate removes that set
and retains such controls as Menu (5), AC Back (7), Home (17), power and volume.
This is shipped PineBoard behavior, independent of the SDK usage labels.

`-[PBSceneManager _eventsCanBeDeferredToSceneHandle:]` requires:

- A scene exists and is valid.
- Its settings are foreground and `contentState == 2`.
- For `UIApplicationSceneSpecification`, `isUISubclass` is true and
  `(deactivationReasons & ~0x20) == 0`.

Every rejected case has a `Will not defer events to … scene` log, including
the scene identifier; the deactivation case logs the reason mask description.
`_updateFocusDeferralsIfNeeded` creates a BKS target with PID and scene token,
installs it with reason `PineBoardFocusDeferral`, and logs
`Updated events to new focused scene … pid: …`.

The scene layout's event-focus acceptance also follows readiness:
`PBApplicationSceneView.canBecomeFocused` requires effective presentation
mode 3, `_eligibleForFocus`, and `sceneHandle.isContentReady`.
`PBSceneLayoutViewController.setFocusedSceneLayoutElement:` calls
`setAcceptsEventFocus:` with the element's readiness.

These checks give a concrete scene/focus boundary to measure. They do not prove
the failed new Setup run had a bad scene or require altering any readiness gate.

## Original live diagnostic plan

Use the unmodified new Setup path and a normal consumer Select down/up pair
with one stable sender and a short physical-style hold. Do not synthesize
pairing or send `helloAnswered` directly. Capture these boundaries for that
single press:

1. Backboard/PineBoard HID routing and the foreground scene receiving the event.
2. `EventDroppingWindow` debug message, plus the actual press type and phase.
3. If delivered, Hello's focused view, `_hasDrawingStarted`, and ScenePhase at
   `0x100047600`. Prefer read-only logging of these values to modifying them.
4. The normal `Remote pressed.` then `Hello view remote paired. Going next.`
   messages and the next setup screen.

This separates a transport/device-metadata fix from a scene/focus fix. The
offline evidence supported normal Select and Menu event mappings for the new
remote panel, but did not then establish a fix for Hello. Do not
restore legacy feature overrides, force drawing/paired state, broaden Setup
entitlements, or remove readiness checks to make the test pass.

### Observer-only diagnostic hook design

The first useful hook needs no private Swift ABI or fixed image offset:

1. Restrict injection to `com.apple.Setup`; resolve
   `_TtC5Setup19EventDroppingWindow` by Objective-C runtime name and wrap
   `sendEvent:` using the project's chosen runtime-hook facility. Always call
   the original exactly once with the original event.
2. For the bounded test press, record window class, key-window status,
   `windowScene.activationState`, scene session identifier, and each
   `UIPress`'s type, phase and timestamp before and after the original call.
   Read `dropsEvents` with `class_getInstanceVariable`/`ivar_getOffset` and a
   byte load; do not write it. Query the scene's current focus through an
   public read-only `window.windowScene.focusSystem.focusedItem` accessor.
   Log numbers and runtime class names, not typed text or account content.
3. Wrap `SASBookendCallbackConfiguration`'s verified Objective-C methods
   `initOnAnimationWillBegin:onAnimationDidFinish:` and
   `setOnAnimationUIUpdateSignal:` to add logging while preserving and invoking
   the supplied blocks unchanged. Check method encodings and block ABI before
   implementing wrappers. This distinguishes a drawn background from delivery
   of the Cursive Hello lifecycle callbacks.
4. If the window receives and delivers Select but Hello remains inert, measure
   the two actual gates. `_hasDrawingStarted` is an Objective-C ivar on
   `Setup.TVHelloManager`; resolve its offset dynamically on a captured live
   instance, using a weak reference and main-thread access. Do not heap-scan or
   hardcode `0x28` in shipped compatibility code. The SwiftUI ScenePhase is a
   value-type environment, so `windowScene.activationState` is useful context
   but is not a substitute for reading the callback's installed environment.
   Capturing those Swift values requires a Swift-ABI-aware diagnostic or a
   debugger at the semantically found tap callback; do not cast it to an
   ordinary C function pointer.
   Matching metadata exposes no Objective-C methods on
   `_TtC5Setup14TVHelloManager`, so there is no concrete Objective-C `init`
   hook for capturing this instance. Do not assume NSObject initialization or
   KVC support on its `_SwiftObject` superclass. A debugger can inspect focus
   without changing it through `[UIFocusDebugger status]`,
   `preferredFocusEnvironmentsForEnvironment:`, and
   `checkFocusabilityForItem:` on the main thread; these declarations are in
   the selected tvOS SDK's public UIKit headers.
5. In PineBoard, observer wrappers on
   `PBSceneManager._eventsCanBeDeferredToSceneHandle:` and
   `_updateFocusDeferralsIfNeeded` should log the original result, scene PID,
   readiness/foreground/deactivation values and selected target. Preserve the
   original result and all original routing calls.

Enable debug for only `CompanionSetup` / `EventDroppingWindow` and
`CompanionSetup` / `TVHelloView` during the bounded capture. Producer
preferences and live-reader flags are separate controls; both must be checked.

### Scoped logging validation, 2026-10-24

The guest has no `/usr/bin/log`. Matching tvOS 27.2 `LoggingSupport` exposes
`OSLogPreferencesSubsystem.initWithName:` and
`OSLogPreferencesCategory.initWithName:subsystem:`. Retain the subsystem while
using categories: the latter store it weakly. Category `enabledLevel`,
`persistedLevel`, `effectiveEnabledLevel`, and `effectivePersistedLevel` use
signed 64-bit values (`Tq`); `isLocked` is `BOOL`. `setEnabledLevel:4` selects
the preferences enum's `debug` value, rather than `os_log_type_t`. The setter
sends a synchronous preferences-type-3 install to `com.apple.logd.admin` but
discards installation errors. Verify persistence with a newly initialized
subsystem and its on-disk category dictionary, not only the mutated instance.

A temporary native helper initially failed readback without logging-admin
authorization. Signing that diagnostic helper with `platform-application` and
`com.apple.private.logging.admin` allowed the two category entries to persist
as `Level.Enable = debug`; a fresh helper also reported
`os_log_type_enabled(..., OS_LOG_TYPE_DEBUG) == true`. These are temporary
diagnostic privileges, not additions to the product. Before mutation, both
category entries were absent. The helper saves rollback state, refuses
preexisting target entries, and restores absent entries through category
`reset`; `_resetCategory:` removes the subsystem preferences file when its last
entry is removed. It reloads between mutations to preserve unrelated entries
and refuses a changed target entry during rollback. Restore after capture.

The existing icli live reader creates `OSLogEventLiveStream`, installs its
event handler, and activates it without setting flags. Matching framework
analysis shows the default flags are zero. The host `/usr/bin/log` live path
proves bit 0 includes Info and bit 1 includes Debug: its `_log_flags_s` metadata
orders `show_backtrace`, `show_info`, `show_debug`, and its live path reads
offsets `+4` / `+8` before OR-ing stream flags `1` / `2`. Matching tvOS
`_activateLiveStream` maps those bits to diagnosticd request flags `0x100` /
`0x20`. Set `flags = flags | 3` **before** `activate` to include both. These
reader flags do not alter producer preferences.

A separate temporary native capture, bounded to 30 seconds / 5,000 entries and
filtered to Setup and PineBoard, then received real Info and Debug events
(one capture: 4,579 entries, including 1,497 Debug). This proves the previous
notice-only captures did not cover all severities. No `CompanionSetup` events
appeared in that capture, so absence alone still does not establish which
Setup gate failed. Event proxy properties must be sent directly through
Objective-C dispatch, as icli does: a forwarding proxy may return false from
`respondsToSelector:` for getters it nevertheless implements through
forwarding.

The subsystem spelling was independently rechecked in matching
`CompanionSetupKit`: `CSKConstants.logSubsystem` at `0x1d2c7b13c` returns Swift
small-string words `0x6f696e61706d6f43` and `0xee0070757465536e`. Their
little-endian payload is exactly `CompanionSetup` (14 bytes), without a
`com.apple.` prefix. LoggingSupport's setter has no explicit app-relaunch or
notification call beyond its logd request; propagation to existing producer
handles belongs to logd/libsystem_trace and was not established by this static
analysis. A cold boot of the disposable setup-test clone with the scoped
preferences installed disambiguates producer initialization.

Temporary evidence artifacts: `/private/tmp/tvremote-logging-cache-objc.txt`,
`/private/tmp/tvremote-logging-analysis.json`,
`/private/tmp/tvremote-logging-stream-analysis.json`, and
`/private/tmp/tvremote-host-log-ipswdisasm.txt`. Host CLI evidence used native
ipsw disassembly because the separate host REA provider startup timed out.

| Scoped logging observation | REA evidence ID |
| --- | --- |
| `debug` maps to preferences level 4 | `ev_e1398c4765ff2551f63f1c839ed84477a300026e7f30852da869a5ff28eb5198` |
| Category weak subsystem reference | `ev_1cece862c7cae3586c1289ae621e336e05cdbebc059d55b9cc7cd479fe9f4c64` |
| Per-category enabled setter/install | `ev_807b6898c67b7fa596836c62e8100457b944fff83199dd6422da2fd43545e7af` |
| Category reset removes entry / last file | `ev_540c83a12ace2814151c9af46986f04858750948ec64f630399e7a9821c4387a` |
| Synchronous logd admin transport | `ev_d5b61b5cd11b0339a98c3a1bac761bfb7f1ff4815904371ea5a58876986f2c8c` |
| Stream base init leaves zero flags | `ev_2be86dcf343a27119ddeed73d15519bfac0813017d1ce63ab73f353f48c038e3` |
| Matching tvOS stream flag remapping | `ev_7b92ad0bc997c0ce5252e2c0c2a5e8c858a417f90fd087e988fc93fe8033934d` |
| Complete window flow / clean-delivery log bypass | `ev_df2b9ea001b7353bf0e2822377cdf45c0d41ca3b3da61f7568526cd6bc2d5637` |
| Exact window logger constructor/category | `ev_42a1cb84ae3001d4b3061d238107ef62eeeaa9bf9be86085daebb113962f9012` |
| Exact Hello logger constructor/category | `ev_895590a11e2c40c9575904eb7acf345a8214491ec42eac832556e56520ae1b43` |
| Hello guards followed by Default-level remote log | `ev_8154a42aa29e8fd2f77d0e3f97a3f517eccc474ba272f98eca725f1552b03f15` |

## Evidence ledger

REA/Hopper decompilation is recovered pseudocode, not original source. Addresses
are analysis anchors for this build, not offsets to hardcode in a patch.

| Observation | REA evidence ID |
| --- | --- |
| Hello focusable + single tap body | `ev_a9ece8c1ed9df8b26c04a621f8451e76e44aef08c853899eaf3475501bfb7b09` |
| Tap callback drawing + active gates | `ev_a4b76a7a8aab038818e1cc5e14ff40bc473d1aa01b1654115a73e0ee62812830` |
| Exact byte load in callback assembly | `ev_2be14fc1b527e3c79040a4a437af3a70eeac4f5a359c2312043c4bbe22dbc353` |
| Parent normal hello command | `ev_4fe49dbb67bd216fdf32bda6a79a09d2d6fd330a5a9a799c0eedfb1301256a90` |
| Cursive callback registration | `ev_1088553f6e867e4df03f84d43d5a4cf4c9ac98e0c91048210bf054876a36de99` |
| Drawing started producer | `ev_89e78278c021bd0e37af362b92a73adc79c32dfb8b89f41db1920d118186bad9` |
| Drawing flag mutation consumer | `ev_b6303d4b283779ea431c6dca7564798d7c4e910ded02feff94c1caca9111e683` |
| Drawing-state view callback | `ev_5fc359a948d6c02bdffc2b7f0c7a4bd4c885458870e6bbb37bf9104697e83a5a` |
| ScenePhase environment read | `ev_efe7ddbbff8d970a0446d5729d725e9d8fd77397491a2eb3698040d40049e17f` |
| EventDroppingWindow delivery | `ev_f10ddc6196da767beae2ff919d918bf48760bd4b26ae2b90e469983e39479ab5` |
| Event logger category | `ev_358aed1a3dec665597b2e84848e7da548fbcbf5eaa36ae4b55479c07ef3d6706` |
| Main view gate conditions and default focus | `ev_24b2a147e021a95956e0ea6acf639b3d3533da77396043183889560fd442b643` |
| Restart/screensaver suppression | `ev_527f04a8b4dfb104d9a52eed3c4e8f1e493f31d8560c2749fe0ee3c3ab4ca3d5` |
| Pairing transition suppression | `ev_257280584ea93df966f312c9af31b27d8d41980ef6d439b77666c536c7f113ac` |
| Normal BKS dispatch rules | `ev_5ae109cec8fadd72f4ff461375fc61e378aa365f3d9bcf4627605787a6ebb488` |
| Keyboard-focus predicate without sender restriction | `ev_20db42f4d5b9602d1c76c36f6444d9dfd65af194ebdfa7dd4b12d85a1552242c` |
| Actual keyboard-focus press set | `ev_b91122666e8b5f9b93823757535f1bf6cdeb9c3ef010085d0f7cdee5eb103384` |
| Scene deferral readiness/activation gate | `ev_7acdd185b56827c2a53626aa0075b56d26e1f54e31fa7259def0e4ffb63da588` |
| Scene focus target and deferral update | `ev_a88ddfab6667d556462d7a885f0db790507a3090780a8b030657229b810ebc61` |
| Scene view focus eligibility | `ev_6550afe210ea5b9c1f624dac068095f89b0807eac41c40890e32e8f7fe1f039d` |
| Layout accepts event focus when ready | `ev_745c06e3e8e8d89e6bf5344f5a2175955abf0b03874552bc38c42cddfc680fa0` |

Local matching-cache disassemblies (ipsw, explicit unslid addresses, no guest
execution): `/private/tmp/tv4k4-tvos27-hidpress-disassembly.txt`,
`/private/tmp/tv4k4-tvos27-tap-press-disassembly.txt`, and
`/private/tmp/tv4k4-tvos27-tap-shouldreceive-disassembly.txt`.
