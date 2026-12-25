[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Accessibility

## Nested accessibility snapshots

`ui.tree` (alias `accessibility.tree`) keeps its existing flat result unless
the RPC params contain `"nested": true`. `nested` must be a JSON boolean.
For example:

```json
{"method":"ui.tree","params":{"nested":true,"max_elements":500,"max_depth":32,"timeout_ms":5000}}
```

Nested snapshots accept only integer bounds: `max_elements` defaults to 500
(1–2000), `max_depth` to 32 (1–32, with the root at depth 0), and `timeout_ms`
to 5000 (100–10000). They preserve structural nodes: omit `visible_only` and
`limit`, and do not enable `clickable_only`; these filters are rejected.
The daemon verifies the same foreground application and PID before and after
the snapshot. A changed or unverifiable foreground returns an operation error.

The native walker starts from that application's AX root and reads immediate
children through private iOS attribute 5001. Attribute 5002 independently
checks each child's parent; labels, frames and visible/explorer arrays do not
establish relationships. The result contains `source: "ax"`, `format: "nested"`,
`relationship_source`, `roots`, and a unique-node `count`. Each node has a
snapshot-local `id`, `label`, `identifier`, `role`, `frame` (or null), `depth`,
`children`, `children_status`, `parent_verified`, and `query_errors`.
Repeated nodes use `ref`; `cycle` distinguishes an active ancestor from a
shared node. IDs do not persist between snapshots. `action_eligible: false`
marks the snapshot as diagnostic; its IDs are not tap selectors.

Inspect `status` (`complete`, `partial`, or `unavailable`), `truncated`, and
`truncation_reasons` before consuming the tree. Element, depth, query and time
limits produce partial results; the query budget is `max_elements * 8`.
`limits`, `queries`, `elapsed_ms`, and `parent_checks` (verified, mismatch,
unavailable) expose the walk's bounds and relationship checks. Per-node errors
include the attribute number and native error code; optional text or frame
attributes can be unavailable even when the structural walk is complete.
`symbols`, `switches_before`, and `switches_after_restore` expose native API
availability and accessibility switch restoration; `native_exception` is
included if a native exception prevented the snapshot. `foreground_before`,
`foreground_after`, and `runtime` identify the verified app and serving daemon.

`readiness` reports `switches_enabled_for_invocation`, `retry_attempted`,
`retry_resolved`, `wait_ms`, `max_wait_ms`, and `initial_query_errors`.
Only an invocation that newly enables an AX switch may retry the first root
label query after error -25215 with no value. It waits once for 400 ms only
when more than 400 ms remain, sharing the original deadline and query budget.
Resolved initial errors stay in `readiness.initial_query_errors`; child errors
do not trigger this retry. Attribute calls request at most a 100 ms messaging
timeout, but private API calls can exceed it if the OS does not honor it.

This is an opt-in diagnostic path using private iOS AX symbols and attribute
numbers, whose availability and behavior can change between OS releases.
Partial checks remain necessary on each snapshot. Run the native walker tests
from the checkout on a Mac with Xcode tools:

```sh
VPhoneDaemon/Tests/run-hierarchy-tests.sh
```

The runner builds in a temporary directory, checks injected child/parent links,
cycles, malformed values, limits, timeout failures and readiness recovery,
prints native coverage, and removes its outputs. The script also accepts an
absolute invocation path from any working directory. It does not require a guest;
these tests do not establish compatibility with every iOS build.

## Element actions and accessibility settings

### Home Screen and the element methods

The `ui.element.*` methods (`executeElement` in `GuestAPI+Element.swift`) find
one element in the verified foreground application by `text`, `identifier`,
`role` or a nested-tree `path`, then read it or act on it: `activate` performs
the named accessibility action, `focus` moves the assistive-technology cursor,
`set_value` writes the value and `attributes` reads it. `methods.list` defines
the params and results. An `action` name the guest does not know is an
`invalid_param` error on the wire whose message lists the known actions.

At the Home Screen the foreground is SpringBoard, not an app, and IcliKit's own
element helper needs a verified frontmost app. The flat `ui.*` reads and
`ui.element_at` therefore take a daemon-side path: `vp_icli_ax_elements` and
`vp_icli_ax_element_at` in `Native/vphoned_icli_ax.m`, thin wrappers over the
`icli_ax_elements_json` and `icli_ax_element_at_json` symbols that IcliKit
already links, ask the foreground process by its pid. Observed on a live iOS 27.0.1 guest at the Home Screen
(after a hardware `home` key): `apps.foreground` reports
`com.apple.springboard` with `verified: false`, and the flat `ui.tree` and
`ui.element_at` answer from the Home Screen where they used to fail with
`unavailable`.

Since icli 1.1 the frontmost lookup verifies SpringBoard as well, so on iOS
`apps.foreground` reports it with `verified: true` and source `runningboard`.

Since icli 1.2 IcliKit's helper also lists what SpringBoard draws over an app,
such as an alert or the paste question, marked `system: true`. The `ui.*`
methods ask the foreground process alone, and `ui.describe` drops those
elements, so their answers are what they were.

### AX attribute and action ids

Probed on the same iOS 27.0.1 guest against Settings with a throwaway tool
calling `AXUIElementCopyAttributeValue`, `AXUIElementSetAttributeValue` and
`AXUIElementPerformAction` with numeric ids (the ids are `AXElement`'s own
getters in AXRuntime, read from their disassembly, then confirmed live):

| Id | Kind | Meaning | Live result |
| --- | --- | --- | --- |
| 2001 | attribute | label (`AXElement.label`) | string, e.g. `Airplane Mode` |
| 2004 | attribute | traits bitmask; enabled is bit `0x100` (NotEnabled) clear | Airplane row `0x20000200000041` (enabled); the disabled Wi-Fi toggle has `0x100` set and `ui.tree` reports `enabled:false` |
| 2006 | attribute | value (getter and setter) | set `vptest` on the Search field, read back `vptest` |
| 2010 | action | activate (`AXElement _performActivate`) | `perform 2010` on the Bluetooth row returned 0 and opened the Bluetooth page; -25200 (unsupported) on the Search field |
| 2018 | attribute | focused: read for the state, set with `{focused:1, assistiveTech:"UIAccessibilityNotificationVoiceOverIdentifier"}`; `focused:0` clears | Search field (`UISearchBarTextField`) and a `UISwitch` read 0, then 1 after the set, then 0 after clearing; vphoned's existing entitlements, VoiceOver off (and on for the switch) |

Other ids seen: 2085 is `speakThisString`, not the label; 2094 is
`isNativeFocused` (reads 0); `perform` 2044 (`setNativeFocus`) returns -25200.
There is no enabled attribute: `AXElement` has no enabled getter.

Set-focus. AXRuntime's `-[AXElement setAssistiveTechFocused:]` sends only
`{focused:1}`. The app's handler (`_iosAccessibilitySetValue:forAttribute:` ->
`_accessibilityHandleATFocused:assistiveTech:`) needs the assistive technology
identifier: without the `assistiveTech` key it does nothing with VoiceOver off,
and with VoiceOver on it raises `-[NSDictionary setObject:forKeyedSubscript:]:
key cannot be nil` and Settings aborts (Preferences .ips, SIGABRT; a raw set
returns -25204 then -25215 as the app dies). It is not an entitlement
failure: AXRuntime's only entitlement string is `com.apple.accessibility.api`,
which vphoned has, and adding `com.apple.accessibility.voiceover` (the one extra
entitlement `vot` carries) changed nothing. With the key, using vphoned's
existing entitlements and VoiceOver off, the Search field (`UISearchBarTextField`)
read back 2018 = 1 and, after `{focused:0, assistiveTech:...}`, 0; with VoiceOver
on a `UISwitch` did the same and Settings stayed up. The state persists in the
app after the caller exits. SwiftUI rows (Bluetooth) accept the call (return 0)
but 2018 stays 0, with or without VoiceOver. 2094 (`isNativeFocused`) stays 0 and
the field's keyboard focus (traits `0x200000`) does not change: 2018 is the
assistive-technology cursor, not first responder. The set is ignored by SwiftUI
rows and works on UIKit views. VoiceOver was enabled with
`_AXSVoiceOverTouchSetEnabled(true)` for some runs and restored to 0, read
back 0.

`perform` of 2007-2013, 2017, 2019-2021 on the Search field returns -25200
(unsupported, 2010 included) and 2014-2016, 2018 and 2022 return 0 with no
change in traits or value. The only path found that gives a text field keyboard
focus is the tap `ui.tap_element` already sends: traits gain `0x200000`.

Keyboard focus of a text field shows in traits bit `0x200000` (`ui.tree`
traits `0x2200040400` unfocused, `0x2200240400` focused); no 2000-3100 boolean
attribute changes with it.

### Accessibility settings symbols

Each feature of `accessibility.get`/`accessibility.set` maps to a getter and a
setter exported by `/usr/lib/libAccessibility.dylib`. Resolved with `dlsym` and
exercised on a live iOS 27.0.1 guest with a throwaway arm64 tool (pushed with
`push`, run through the machine socket's `shell` request): each setter flipped
the value, the getter read the new value back, the setter restored the original
and the getter read the original again. Bool setters take a `Boolean`.

| Feature | Getter | Setter | Guest round trip |
| --- | --- | --- | --- |
| `voiceover` | `_AXSVoiceOverTouchEnabled` | `_AXSVoiceOverTouchSetEnabled` | 0 -> 1 -> 0 |
| `assistive_touch` | `_AXSAssistiveTouchEnabled` | `_AXSAssistiveTouchSetEnabled` | 0 -> 1 -> 0 |
| `switch_control` | `_AXSAssistiveTouchScannerEnabled` | `_AXSAssistiveTouchScannerSetEnabled` | 0 -> 1 -> 0 |
| `reduce_motion` | `_AXSReduceMotionEnabled` | `_AXSSetReduceMotionEnabled` | 0 -> 1 -> 0 |
| `full_keyboard_access` | `_AXSFullKeyboardAccessEnabled` | `_AXSFullKeyboardAccessSetEnabled` | 0 -> 1 -> 0 |
| `text_size` | `_AXSCopyPreferredContentSizeCategoryName` (returns a +1 `CFString`) | `_AXSSetPreferredContentSizeCategoryName` (takes a `CFString`) | unset -> `UICTContentSizeCategoryXXXL` -> `UICTContentSizeCategoryL` |

All six pairs resolve on this guest, so none is marked unavailable. The text size
getter returns NULL on a guest whose size was never set (the state of this guest
before the test); passing NULL to the setter returns it to that unset state.
The probe returned the guest to its starting values.

`accessibility.get` reads one `feature`, or all six when it is omitted, and
`accessibility.set` changes one persistently; `methods.list` defines the
params and results. `text_size` reports `l` when the getter returns NULL
(never set).

`accessibility.set` calls the setter, reads the value back, waits 2 seconds
and reads it again, so it takes at least 2 s and under 3 s while holding the
interface lock. It succeeds only when the second read equals the requested
value. When the guest reverted the setting it fails
`unavailable` and the message carries the settled value; for `text_size` the
settled value is mapped as in `get` (NULL is `l`; an unmapped name fails
`unavailable` with the raw name in the message).

Setting `voiceover` or `switch_control` to true first writes the feature's
first-use confirmation preference as `mobile` (`VoiceOverTouchUsageConfirmed`
in `com.apple.Accessibility`; `AXSAssistiveTouchSwitchUsageConfirmedPreference`
in `com.apple.AssistiveTouch`), as if the user had pressed OK on the SpringBoard
alert, so no alert appears and the setting holds. Without it the guest shows
the alert and turns the setting back off. The write happens only after the
feature is confirmed available, and it persists after the feature is disabled.
