[HomeView distance: native UI consumers](../homeview_distance_consumers.md)

# Timer activity and ActivityInput

## Follow-up: reaching the Timer fullscreen activity

The ordinary Timers configuration row is not evidence that AnalogTimerView
is on screen. This pass recovered a separate App Intent entry and the native
ActivityKit lifecycle. It did not establish a tap or URL sequence that opens
fullscreen from the configuration List.

Native Timers metadata declares `TimerActivityStyle` cases in order `round`,
`capsule`, `platter`, `fullScreen`. `ShowTimerActivityIntent.perform` continuation
`0x1000495b0` reads the timer ID and style parameter, logs its style request,
and calls `MTActivitiesUpdater.requestTimerStyle(timer:style:)` with the style
tag plus one. Thus fullScreen is `RequestedStyle` **4**. Independently,
`OpenTimerEntityIntent` continuation `0x100073648` requests literal 4 when the
selected MTTimer's state equals 3; other states navigate the application's
configuration flow. REA
`ev_33b5ade602c2b66bf254bdd7f3d4305d2f34c792d596d5f2d8b1a423364b2eab`,
`ev_3fdd06737258fa36e3a8abb298a69cd36b877c4d1014f4d7389cca1d0d47e611`.

The shipped `Timers.app/Metadata.appintents/extract.actionsdata` declares
ShowTimerActivityIntent discoverable, with required ID and style parameters,
default style `fullScreen`, `openAppWhenRun: false`, authenticationPolicy 0
and no requiredCapabilities. These are App Intent declarations, not proof
that an arbitrary caller has ActivityKit's downstream permissions. No
pairing, account or persona argument appears in this style request.

### A style request requires an existing activity

MobileTimerSupport's MTActivitiesUpdater is a pure Swift `_SwiftObject`, with
no Objective-C selectors in its native ObjC method metadata. Its timer method
`0x1b2ab0b44` continues at `0x1b2ab0c20`: enumerate
`Activity<TimerActivityAttributes>.activities`, match the timer ID from the
attributes' TimerContext, set the context's requestedStyle, retain the current
relevanceScore, create ActivityContent with no staleDate, and await
`Activity.update`. **No matching activity means return without creating one.**
REA `ev_368bdccab6b643d0627af5f3ac1c32b987e5d2a9cc2870a91a1b761f484512ca`,
`ev_bc47ca2ad0774a2d729a189c84960d58015b47abee0802e357566d5d5dc7108c`.
The RequestedStyle rawValue getter `0x1b2ab0a34` is an identity return, so the
argument 4 is also its raw value
(`ev_29d6f347071b9ff1766ee3b3a8a108eaf93b16a2f8e2f87d3db2d4291eee24f3`).

There is a separate, real Objective-C creation route:
`MTActivitiesManager.contextForTimer:` creates a TimerContext from the native
MTTimer; `timerProxy` returns TimerActivityProviderProxy; its
`createActivityWithContext:completion:` bridges a Swift method with completion
`@Sendable (NSError?) -> Void`. Its update method has the same one-error
completion shape. This differs from the alarm update method, whose completion
also contains an optional String. The native timer creation selector is at
`0x1b2aa6ac0`; its exported Swift dispatch thunk is `0x1b2ab45b4`.

`MTActivitiesManager.createActivityWithTimer:completion:` (`0x1b2a426b0`)
builds that context, sets requestedStyle derived from MTTimer.timerContext's
`kMTTimerRequestedActivityStyle`, then forwards to the proxy. The conversion
table at `0x1b2ad9678` maps dictionary values 0/1/2/3 to RequestedStyle 4/1/2/3;
an absent value yields 0. A freshly constructed context therefore need not
equal the manager's derived requested style. REA
`ev_0276e369476a19f2093945cf2a83a72721e22d8d7c4c8719ccb8ee81932c617a`,
`ev_3e5ede28dc558da954a57231ba4cc4b99521284038ef0595209bb6e375185800`,
`ev_2f51af2e5ca29ff9fa1f95bf0cca77de01b24d54d60a919f9b2baacd44357aed`,
`ev_139a4d5fdc1c7b59eefced08276e40330e9c70217fb12cf36bb0c5fe1f5e9ac3`.

The proxy's create worker reaches `0x1b2aa1db8`, rejects an activity with the
same TimerContext ID, then calls `0x1b2aa907c`. That builds an ActivityKit
Activity.Request using all presentation destinations and a process content
source, then calls `Activity.request`. There is no paused-state, pairing,
persona or account rejection in this bounded provider path. Downstream
ActivityKit admission remains a runtime question. REA
`ev_03601e4831e040f264fd3389336af6b500f85b48091d6e1dbfb999dbd147b2a8`,
`ev_dc383ce60012bbc20da4f7a6957fac1c9a6c2006e9abc42be9ac335cdc7141b8`.

### Native coordinator's timer-state policy

MobileTimer's MTActivityCoordinator `source:didAddTimers:` block
`0x1a3f1d7fc` calls MTTimer.state and only creates an activity for state 3
(`createActivityWithTimer:completion:` through selector stub `0x1a802f900`).
`processTimerStateUpdate:fromTimer:` (`0x1a3f1ebf4`) identifies state 3 as
`starting/resuming timer`. When the previous state is 1 or 2 it queues
`0x1a3f1eec4`, which calls **updateActivityWithTimer**, not create. New state 2
also calls that update selector through block `0x1a3f1efc4`. This explains why
resuming alone need not repair a failed initial activity creation; it does not
prove which failure occurred on the VM.

This coordinator evidence was decoded directly with `ipsw dyld disass` against
the original cache and its symbol cache. REA's cold MobileTimer provider failed
startup after 120 seconds; no REA function evidence is claimed for it. Saved
raw assembly: `/tmp/homeview-transport/mobiletimer-added-activity.asm` (SHA-256
`1631ef425fdf71cf60a5f36b633687a80aca5058a1292e837ca2a7f82a162b0c`) and
`mobiletimer-state-activity.asm`
(`2b7f9ae465cfea74756efbf05996e95ea417f9662dad5b9bf9e12f1e8ee0a31b`).

The sibling runtime investigation reported one owned paused timer and an empty
native timerActivities callback. That is consistent with the updater's no-op
path; it is not a runtime result observed by this static pass. No guest
activity, timer, account or patch was changed here.

Additional extract identity: MobileTimerSupport SHA-256
`48fc136fdfd46a121b0d6882fb2c5632137de6b733a21c19739bd02a1bc46099`;
MobileTimer `57befb0a7699b270effb5b9c872c45cfaf523b18c04940629b38fa9659cf4ff9`.
Full-cache Swift/ObjC inventory is
`/tmp/homeview-transport/MobileTimerSupport-native.txt` (SHA-256
`8126e837fe5784f7deca3f74e8623bba6d1729f73f0ab73aea40c44229b879b4`).
REA snapshot `mobiletimer-support.snapshot.json` retains the corresponding
native function dossiers. Timers' snapshot was saved after the intent trace.

## Follow-up: ActivityInput error 0 and daemon ownership

A parent-run helper calling the native TimerActivityProviderProxy create path
received an error wrapped as `com.apple.mobiletimer` code 0 with description
`com.apple.ActivityKit.ActivityInput error 0`. That description alone does not
identify an entitlement failure. ActivityKit's shipped Swift metadata names
ActivityInputServerError.Code cases `invalidInput`, `notAllowed`,
`configuration`, `connection`, `unknown`, in that order. Its raw initializer
`0x25080f110` accepts integers 0...4 unchanged; raw getter `0x25080f124` and
CustomNSError.errorCode getter `0x25080f16c` read the same enum byte. Thus
ActivityInput **0 means invalidInput**. The errorDomain getter `0x25080f150`
returns `com.apple.ActivityKit.ActivityInput`. errorUserInfo `0x25080f174`
also preserves an optional underlying error; flattening localizedDescription
can lose the narrower reason.

The parent's matching liveactivitiesd requestResolver log supplied the narrower
reason: `is not permitted to specify multiple process content sources`.
SessionCore's exact static gate at `0x257130868` compares the requested process
descriptor with the requester's descriptor (`0x2571309b4`–`0x2571309bc`). An
equal descriptor is accepted. For an unequal descriptor, it reads the
ContentSourceResolver.Permissions.multipleProcessContentSources boolean
(`0x2571309d4`); false branches into the rejection/log path, whose literal
reference is `0x257130b94`. Despite the wording, this gate can reject a
**single foreign process source**, not just an array containing multiple
sources.

Permissions construction at `0x257130ee4` reads
`com.apple.private.sessionkit.permitMultipleProcessInputs` at `0x257130fe0`,
calls `hasEntitlement:` through stub `0x25801cf90` at `0x257131004`, and places
the result in the permissions flags (`0x257131054`). Independent read-only
codesign inspection of the original HomeView mobiletimerd confirms that
entitlement is true. The parent reports the installed mobiletimerd matches
the original binary and retains that entitlement. A helper signed with the
app's entitlements therefore does not reproduce the daemon's native creation
authority. This explains this particular helper failure; it does not prove
why normal timer creation originally failed, or that a daemon-entitled helper
will successfully present a scene.

This bounded follow-up used full-cache Swift metadata and direct `ipsw`
disassembly, without opening a new REA session. Artifacts under
`/tmp/homeview-transport`:

| Artifact | SHA-256 |
| --- | --- |
| SessionCore | `df6e403abc56da99ce5b23be4ab117f63b431b5b7ae26762e391bbeba694a586` |
| activitykit-input-error.asm | `b673c870601789766e5348af5a81d95fafc4ce2a84dd9a3251fe3ce1da4e2251` |
| sessioncore-multi-input-gate.asm | `4230dc095586b4402e8d3eb7c9ab11a1986f970cb518b44db5b7c8b4f86e00ff` |
| sessioncore-content-permissions.asm | `95889968e442f4b4e19b0154de3e38329d73232d58f5bec9ad50a5a68c9d4242` |

### Subsequent ephemeral and unbounded request checks

After adding only permitMultipleProcessInputs, the parent reported the native
helper advanced to `Requesting process is not entitled to make this request`.
ActivityKit's `ActivityAuthorizationError.failureReason` references that exact
literal at `0x2507f4ed8`. It is a shared authorization failure description,
not the name of one entitlement.

The specific native timer request sets **isEphemeral=true and
isUnbounded=true**: at MobileTimerSupport `0x1b2aa9728`/`0x1b2aa972c`, x6/x7
are both 1 before the typed Activity.Request initializer at `0x1b2aa9730`.
SessionCore's authorizer checks these flags in order:

1. `0x257132b2c`: read ActivityRequest.isEphemeral. If true, test
   `com.apple.private.activitykit.ephemeralActivityRequester` with
   `hasEntitlement:` at `0x257132b5c`. False branches to `0x257133154` and logs
   `Requester is not entitled to request ephemeral activities`.
2. `0x257132b70`: read ActivityRequest.isUnbounded. If true, test
   `com.apple.private.activitykit.unboundedActivityRequester` at
   `0x257132ba0`. False branches to `0x257133210` and logs the corresponding
   unbounded-activities rejection.

Both paths join a throw of ActivityAuthorizationError.unentitled, with its
enum-case symbol explicitly resolved at `0x257133448`. Consequently the
app-entitled helper with only permitMultipleProcessInputs lacks at least the
first of these required permissions; both are required for the exact native
timer request. The original HomeView mobiletimerd carries both. This identifies
these specific gates without asserting that those permissions alone satisfy
every later ActivityKit check.

`com.apple.private.sessionkit.sessionRequest` is checked later at
`0x25713442c`; its successful path skips some target application validation.
It does not replace the earlier ephemeral/unbounded checks. Its missing path
inspects the target LSApplicationRecord and NSSupportsLiveActivities policy,
so treating sessionRequest as the first generic entitlement fix would obscure
the earlier requirements. No entitlement or guest state was changed in this
static pass.

Additional raw disassembly files in `/tmp/homeview-transport`:

| Artifact | SHA-256 |
| --- | --- |
| sessioncore-request-entitlement-start.asm | `a2b429c17b48412f271365e33a51791a9822743cee9f8e5f1036092acdf08cc3` |
| sessioncore-request-entitlement-gates.asm | `4cec3cbf4d8abfe09489ae3ad4665c8160099cfe19be72a07775312127996b83` |
| mobiletimer-activity-request-flags.asm | `ac1588e451d6b76c89ecd1d5285788861307d4c5bb1910adc267f61cdaffa489` |
