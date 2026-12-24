[tvOS 27.2 Setup input investigation](../tvos_27_setup_input.md)

# Hello gesture and window suppression

## Scope and result

Static and live inspection of the native 27.2 beta `Setup` executable (SHA-256
`52815e2959731c961cd259e74c98d6d46263b13a4daca7d9789ee734fea4e44c`),
plus the matching pristine UIKitCore dyld-cache image. Live diagnostics used
the separate `tv4k4-native-setup` clone, preserving the user's configured VM.
Test preparation used `vm clone --new-identity` and reset only the clone's
SetupDone, SetupFinishedAllSteps, and TVBuddyCompletedSuccessfully to false
to exercise the assistant. No tool forced those values to completed; the
source VM's preferences were never reset.
The new assistant remains the intended path;
selecting legacy TVSetup is not a solution to this input issue.

The ordinary consumer Select event has the correct native press type. No
Bluetooth-pairing requirement, HID sender-ID test, or service-identity test was
found in the Hello tap callback or the inspected window delivery code. The
failure is now localized to deferred focus. At actual Select delivery, the
key window is foreground-active, `dropsEvents` is false, and the press is type
4, phase began, force 1. The focus system has no focused item, but its deferred
target is the native Hello SwiftUI focusable item. One normal Up commits that
target; the next Select hits the verified Hello callback and opens Language.
The native `_performDeferredFocusUpdateIfAvailable` method also returns YES
and commits the same target without an arrow. That initialization alone expires
after the native 60-second idle timer; timestamps explain the delayed first-
Select prototype failures. An immediate Select hits the native callback.
The live behavior is `_UIFocusBehavior_WaffleIron`, effective deferral 3, with
no explicit override. Native TV behavior's deferral is 0. Setting the native
override to 0 retains focus past 80 seconds and allows selection of English
and entry to the country picker without an arrow.

The adapter applies that native TV button-focus policy only to an active key
`Setup.EventDroppingWindow` with WaffleIron/default-3/no-override state. It
preserves other explicit policies and uses UIKit's native setter, preference
search and eligibility checks. Scene/key/focus notifications recheck after
native updates finish; there are no private-ivar writes, swizzles, polling
timers or changes to Setup's actual input/readiness/step callbacks. Installed
bundle `da14d7a4` passes the first actual panel Select after more than 65 seconds
idle at Hello; native Manual setup then passes activation and completes to Home
after user-confirmed Terms. Native TV completion/version preferences are set by
Setup itself; no tool forces the completed state.

A separate host transport issue was isolated on Language: an AX panel tap
left English focused, while the identical direct `input.hid` Select entered
Country or Region. Cancelling queued input on panel key loss also cancelled
already-completed AX taps. Press tickets now preserve completed taps across
focus changes while cancelling unfinished holds; a separate connection epoch
prevents any old tap reaching a later guest. The host harness exercises the
actual AX button and view release order for both cases.

## Hello gesture and readiness

`TVHelloView`'s body (`0x100044ba0`, call sites `0x100045418` and
`0x100045528`) attaches `.focusable(true)` and `.onTapGesture(count: 1)`.
Its callback thunk `0x1000496b4` reaches `0x100047600`. There is no
`onMoveCommand` modifier in this Hello body; that modifier is used by other
Setup screens.

Before logging `Remote pressed.` and invoking `remotePairedHandler`, the
callback requires both:

1. `TVHelloManager._hasDrawingStarted == true` (byte at instance offset `0x28`).
2. The installed SwiftUI `Environment<ScenePhase>` equals `.active`.

These checks do not inspect the paired-remote state. A different asynchronous
path can advance after a remote becomes paired, but it does not make pairing a
prerequisite for the local tap path. The eventual parent callback
`0x100077520` checks the server is still in `.hello` before sending
`CSKStepHelloServer.Command.helloAnswered`.

The drawing flag is a real rendering lifecycle signal, not a pairing flag:

- `CursiveHelloViewController` configures
  `SASBookendCallbackConfiguration.onAnimationWillBegin` in `0x10010afd8`.
- Its closure reaches `0x10010b280`, which yields
  `DrawingProgress.started(languageCode:)` to `drawingContinuation`.
- `TVHelloManager` consumes that AsyncStream in `0x100040f7c`; the started
  case sets the `0x28` byte through Observation mutation (and retains `true`
  on subsequent starts).
- `TVHelloView`'s drawing-state `onChange` reaches `0x100048c04`, which
  invokes the distinct `drawingStartedHandler` when the flag becomes true.

`0x1001ba1f4` reads the installed ScenePhase environment. Its fallback emits
SwiftUI's runtime warning about reading an Environment outside an installed
View; it does not query an XPC service or entitlement. Static inspection does
not establish the actual guest's phase or focus at the failed press.

## Window suppression boundary

`Setup.EventDroppingWindow.sendEvent:` reaches `0x10010cce4`. For press events
it tracks press identities so a sequence rejected at its beginning does not
later deliver an orphan release. It uses the window's `dropsEvents` gate and
press phases, without a sender/service-ID check in the inspected code.

The useful debug message is already shipped:

```text
sendEvent presses dropsEvents=%{bool}d dropped=%ld deliver=%{bool}d phases=[%s]
```

Its logger is subsystem `CompanionSetup`, category `EventDroppingWindow`.
The exact subsystem is independently confirmed by the matching cache's
`CSKConstants.logSubsystem` getter at `0x1d2c7b13c`, which returns that Swift
small string. Hello's logger uses the same subsystem, category `TVHelloView`.

**The window message is conditional, not an event trace.** A full control-flow
recheck after enabling debug and cold-booting the setup-test clone establishes
that `dropsEvents == false` together with an empty `droppedPressIDs` set skips
the logger entirely. At `0x10010d088`, a set drops flag reaches the logger at
`0x10010d0bc`; otherwise the stored dropped-set count is tested at
`0x10010d0b4`. Zero branches to `0x10010d614`, then `0x10010d3cc`, bypassing
both logger initialization and `os_log_type_enabled`. Normal delivery can
therefore produce no `EventDroppingWindow` message even with debug enabled.
The eventual call to `super.sendEvent:` remains conditional on the computed
delivery Boolean at `0x10010d5d8` / `0x10010d5f0`.

The window logger constructor `0x10010cc78` uses the exact category literal
`EventDroppingWindow` at `0x10027b3e0` and the CSK subsystem getter. The log
level is explicitly Debug (`0x10010d198`). It is neither a nil-logger fallback
nor compiled-out logging. Hello's constructor `0x1000443b0` independently
encodes `CompanionSetup` / `TVHelloView` as Swift small strings; its
`Remote pressed.` message uses **Default** at `0x1000478fc`, after both the
drawing-started and active-scene guards. Absence of the window message cannot
localize the input failure; absence of `Remote pressed.` remains consistent
with missing tap focus or an unmet Hello guard.

Two callers control suppression:

- `TVMainSetupView` observes
  `server.uiState.restartImminent || server.uiState.isShowingScreenSaver`.
  `0x1000602e0` gates the scene's EventDroppingWindows. When the observed
  condition becomes false, its task clears suppression after 0.25 seconds
  (`0x100060f48` / `0x1000610cc`).
- During `.hello`, `0x100061834` detects `.pairing` → `.paired` and briefly
  gates delivery before its clear task (`0x1000623e0` / `0x100062564`).

The main view also installs FocusState binding and default focus with
`DefaultFocusEvaluationPriority.userInitiated`. Neither existence of the
rendered animation nor a healthy PBS display-state query proves that the
intended Hello view has input focus.

## Native remote mapping, verified on 27.2

UIKitCore's `__UIEventHIDPressTypeForKeyboardHIDEvent` at `0x194776f54`
reads only keyboard usage page (`0x30000`) and usage (`0x30001`). It maps:

| Consumer page `0x0C` usage | UIKit press type | Intended control |
| --- | --- | --- |
| `0x41` | 4 | Select |
| `0x42`, `0x43`, `0x44`, `0x45` | 0, 1, 2, 3 | Up, Down, Left, Right |
| `0x46` | 5 | Siri Remote Back / Menu |
| `0x224` | 7 | Different Back press; not the Menu mapping |
| `0x40` | 17 | TV / Home |
| `0xCD` | 6 | Play/Pause |
| `0xE2` | 20 | Mute |
| `0xE9`, `0xEA` | 102, 103 | Volume Up, Down |
| `0x30` | 104 | Power |
| `0xCF` | 504 | Voice Command |

Keyboard Return (`0x07/0x28`) is not Select in this conversion; a UI may
separately handle its keyboard event. Thus Return alone is not a decisive
comparison for the consumer Select gesture path. This conversion does not
prove all earlier backboard or focus routing accepts an arbitrary event sender.

`GuestAPI` routes ordinary `input.hid` requests to `hidEvent`/`hidPress`.
`vp_hid_keyboard_hold` and its explicit KeyboardLongPress field are used only
when `long_press: true` is requested. Earlier ordinary Select trials did not
take that branch; the hold helper does not explain their failure.
