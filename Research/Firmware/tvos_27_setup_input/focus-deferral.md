[tvOS 27.2 Setup input investigation](../tvos_27_setup_input.md)

# Native focus-deferral implementation evidence

Matching-cache UIKitCore was extracted with ipsw to
`/private/tmp/tvremote-uikit/UIKitCore`, SHA-256
`5ebe74b705bcb0260446ee45a58c94c82dace11d1ad7d488b20aca04b28d45dc`.
The following findings come from native ipsw symbol, Objective-C metadata,
disassembly, and cross-reference inspection. A separate REA/Hopper startup
timed out for this large image; these findings do not have REA evidence IDs.
All addresses below are unslid reveal anchors, not product offsets.

`-[UIFocusSystem _performDeferredFocusUpdateIfAvailable]` (`0x193b136a0`)
returns false if the focus system is disabled, its weak deferred target is
nil, or its effective deferral behavior equals 2. Otherwise it:

1. Preserves the existing deferred item locally and clears the stored target
   through `_setDeferredFocusUpdateTarget:nil`.
2. Builds a context with
   `_simulatedNonDeferredProgrammaticFocusUpdateToEnvironment:` using that
   preserved item; it does not select a replacement target.
3. Marks the context with `_setDeferredUpdate:YES`.
4. Returns `_updateFocusImmediatelyWithContext:`'s Boolean result.

The matching live runtime separately reported Objective-C return encoding `B`.
The method does not create, forward, consume, or replay a `UIPress`. Its true
return describes a successful focus update, not consumption of the caller's
Select event. Eligibility and focus-update handling remain in UIKit's native
context path.

The optimized Objective-C dispatch stub for this selector is `0x198065f10`.
An ipsw xref search across matching UIKitCore finds exactly two call sites:

| Caller | Call site | Native use |
| --- | --- | --- |
| `_UIFocusMovementPerformer.performFocusMovement:` | `0x193b1bd40` | Before ordinary movement, perform an available deferred update unless the request suppresses this path; a true return takes the successful-movement path at `0x193b1be1c`. This accounts for a directional press activating the already chosen item. |
| `UIFocusSystem._setOverrideFocusDeferralBehavior:` | `0x193b13e80` | When the new effective behavior becomes zero, try the deferred update before requesting an ordinary fallback focus update. |

The same dispatch-stub xref search in matching SwiftUI found no call sites.
This is a bounded direct-call result; it does not rule out dynamic dispatch
through another route or other framework images.

`_effectiveFocusDeferralBehavior` (`0x193b13db8`) returns the numeric override
when `_overrideFocusDeferralBehavior` is nonnil, otherwise
`behavior.focusDeferral`. `_UIFocusBehavior_TV.focusDeferral`
(`0x1945b21ac`) returns zero. Do not assign an invented enum name to the live
value 3, infer its source without inspecting the actual override/behavior, or
change that policy to repair input. In the value-3 branch of
`_prefersDeferralForFocusUpdateInContext:` (`0x193b1325c`), UIKit consults the
request's `allowsDeferral`, the next item's deferral mode, and the system's
`hasSeenFocusedItem` state.

The independent `waitingForFocusMovementAction` property is a Boolean. Its
getter (`0x193b190b0`) reads the byte at `0x3c` and its setter
(`0x193b190b8`) writes it. Runtime inspection should use the selector or
resolved ivar `_waitingForFocusMovementAction`, never that offset. A false
value does not imply the separate deferred target is empty.

Matching SwiftUI Objective-C metadata declares
`_TtC7SwiftUI28UIKitSelectGestureRecognizer` as a subclass of
`_TtC7SwiftUI22UIKitGestureRecognizer`, with its own
`pressesBegan:withEvent:`, `pressesChanged:withEvent:`,
`pressesEnded:withEvent:`, and `pressesCancelled:withEvent:` methods. Its
`pressesBegan:` Objective-C thunk (`0x1c1e086b4`, shared bridge
`0x1c1e086e4`) accepts `self`, `_cmd`, `NSSet<UIPress *> *`, and
`UIEvent *`, and returns void. The Swift body (`0x1c1e08e18`) converts real
presses to select-listener events, sends them through the event bridge, and
sets the recognizer's state. A compatibility wrapper should retain that
original call exactly once, including when the deferred-focus attempt returns
false, and leave change/end/cancel delivery unchanged.

Bounded UIKit focus logging is also source-backed. The `UIFocus` category's
override table includes key `UIFocusLoggingEnabled` from both UIKit's
`NSUserDefaults` suite `com.apple.UIKit` and the process's standard defaults.
Using the latter can scope a temporary diagnostic to Setup, with its prior
value restored afterward. Category refresh is registered under Darwin
notification `com.apple.UIKit.LoggingPreferences`; the exported
`__UILogSyncCategories()` function (`0x194542a68`, Mach-O symbol
`___UILogSyncCategories`) synchronizes associated category flags directly.
These logging controls are diagnostic only and are not part of the input fix.

Reproducible local evidence files:
`/private/tmp/tvremote-focus-system-disasm.txt`,
`/private/tmp/tvremote-focus-deferred-callers.txt`,
`/private/tmp/tvremote-focus-movement-deferred.txt`,
`/private/tmp/tvremote-uikit-objc.txt`,
`/private/tmp/tvremote-swiftui-objc.txt`,
`/private/tmp/tvremote-swiftui-select-thunk.txt`, and
`/private/tmp/tvremote-swiftui-select-began.txt`.

## Native focus-policy and idle-expiry evidence

Runtime inspection on the setup-test clone identified the actual behavior as
`_UIFocusBehavior_WaffleIron`, with effective deferral value 3 and a nil
override. The scene's public `focusSystem`, `window._focusSystem`, and
`window._focusSystem._preferredFirstResponderFocusSystem` were the same
instance. WaffleIron's `focusDeferral` getter (`0x194546db0`) reads its
configured `_focusDeferral` field; the ordinary `_UIFocusBehavior_TV` getter
(`0x1945b21ac`) returns zero. The earlier possibility of an explicit scene
override producing the observed 3 was therefore ruled out for this live
instance.

`_setOverrideFocusDeferralBehavior:` (`0x193b13e24`) is a void method with one
`NSNumber *` argument. It stores the override and then evaluates the native
effective policy. A nonzero effective policy invokes
`_startDeferringFocusIfSupported`. Zero first attempts
`_performDeferredFocusUpdateIfAvailable`; if that does not succeed, it calls
`requestFocusUpdateToEnvironment:self` and `updateFocusIfNeeded`. It does not
write Setup state, select a hardcoded leaf, synthesize input, or bypass the
ordinary focus eligibility path. Existing nonnil overrides must be preserved
by a compatibility adapter rather than overwritten indiscriminately.

The timer is material to testing this policy. `_tickHasSeenFocusedItemTimer:`
(`0x193b13818`) invalidates its previous timer and, for effective policy 3
with a focused item, schedules a one-shot timer for **60 seconds**. Its Boolean
argument controls whether to mark `hasSeenFocusedItem` first. A successful
focus update derives that argument from the context's `_isDeferredUpdate`
(`0x193b16e50`–`0x193b16e60`, or a direct true branch when appropriate).
The native deferred-update method marks its context as deferred, so both a
lifecycle activation and the corresponding first-directional-input activation
can start this timer naturally.

When the timer fires, `_hasSeenFocusedItemDidExpire` (`0x193b13d20`) invokes
`_startDeferringFocusIfSupported`. That method resets the seen-item bookkeeping
and, when the effective policy and item mode permit, drops the current focus
and stores the old item as the deferred target. Thus a lifecycle-only focus
activation can appear successful and still leave the first later Select
without a focused item after the idle interval. One prototype's initialization
log preceded the user-interface capture by more than 60 seconds; an immediate
native activation followed by a real Select reached the unmodified Hello
callback. Neither observation proves that a lifecycle-only adapter remains
effective after idle.

`_startDeferringFocusIfSupported` performs the drop using
`_dropFocusAndStartDeferring:NO suppressUpdate:YES`. The suppression does
**not** suppress `UIFocusDidUpdateNotification`: normal focus-update callbacks
still reach `_UIFocusSystemSceneComponent._focusSystem:didUpdateFocusInContext:`
(`0x193bbdfc0`), which posts the public notification with the focus system as
its object at `0x193bbe080`–`0x193bbe090`. Suppression skips only the fallback
focus request in the completion block at `0x193b17a68`–`0x193b17a9c`.
The old focus item is stored as the deferred target only after this drop and
synchronous notification return (`0x193b13ccc`). An observer that needs that
target must therefore defer its work to the main queue and recheck the current
window, scene, focus-system identity, and policy there.

The scene component can replace an explicit override during
`_updateFocusSystemState` (`0x193bbb2ec`). If replacing zero with nil changes
the effective policy back to 3 while an item is focused, the native drop posts
the notification above. If focus was already nil, no new focus notification is
guaranteed; scene-activation and key-window notifications provide separate
lifecycle opportunities. Under effective policy zero, expiry of an existing
timer may reset bookkeeping, but `_startDeferringFocusIfSupported` does not
drop focus.

A manual diagnostic call setting the native override to zero kept the normal
Language focus through more than 80 seconds of idle, after which a real Select
RPC advanced to Region. This validates the native setter's policy behavior in
that test; validation of the final installed product bundle is a separate
step. The source adapter is intended to apply the same native button-focus
policy only to an active, visible, key `Setup.EventDroppingWindow` with
WaffleIron behavior, effective value 3, and no existing override. It leaves
Setup's drawing, scene, press-suppression, pairing, and completion gates intact.

Additional native evidence files:
`/private/tmp/tvremote-focus-immediate-env.txt`,
`/private/tmp/tvremote-focus-send-notifications.txt`,
`/private/tmp/tvremote-focus-scene-notification.txt`,
`/private/tmp/tvremote-focus-startdefer-callers.txt`,
`/private/tmp/tvremote-focus-override-callers.txt`,
`/private/tmp/tvremote-focus-scene-state.txt`, and
`/private/tmp/tvremote-focus-preferred-system.txt`.
