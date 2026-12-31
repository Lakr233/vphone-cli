[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Scripting sessions

A guest has no shell, and the `tvos` preset has neither debugserver nor any
Frida patch, so a script run with vphoned's own identity is the only way to
reach what the guest keeps to itself. The engine is IcliKit's probe (icli
0.10.0): its JavaScriptCore context, ObjC reflection bridge and REPL, run
inside the session process. vphoned adds only what icli leaves to the process
hosting the probe: `api()` answers with this catalog, and `proc.run` runs a
program. IcliKit opens JavaScriptCore at run time instead of linking it,
because iOS and tvOS ship it and watchOS does not, and vphoned reports
`script_js` in `capabilities` only where it can be loaded. `shell` is reported
everywhere, because the interactive route also runs a program from the
bootstrap.

Every session is a process of its own, spawned from vphoned's own executable
(`--session`), so it carries the same signature and entitlements as the
daemon and nothing else. A script that crashes, over-releases an object or
never returns ends its own session and no more: the worker keeps serving, and
`processes.list` shows nothing left behind. Each session leads its own
process group, so a program a script started dies with it rather than
outliving it as an orphan. None of the worker's startup has run in a session,
which is the one thing a script cannot work around: methods that depend on
state the worker set up at startup, such as the virtual camera or the
preloaded HID symbols, are not available through a session's `api()`.

`POST /v1/rpc` with `script.eval` takes `{source, timeout_ms?}` and answers
`{ok, result, output, crashed}`, or `{ok: false, message, output, crashed}`. A
script that throws is an answer rather than a failed request, so its output
comes back either way; `result` is the value described as text and `output`
is everything the script printed. `timeout_ms` defaults to 30000 and is
clamped to 1000 through 600000; a script that outruns it is killed with its group
and the request fails. `crashed` is true when the session died before it
could answer, and `message` then names the signal. `script.info` reports
`available`, `engine`, the globals below, and which of `bash`, `sh` and `zsh`
this guest's bootstrap actually has.

For an interactive session, upgrade `GET /v1/shell` to WebSocket. Admission
is the same as `/v1/events`: no `Origin`, a loopback `Host`, and the host
proxy's token in front of it. `program` selects what runs — unset or `repl`
for the probe's REPL (prompt `probe>`), a bare name resolved from the bootstrap's
`bin`, `usr/bin` and `usr/local/bin`, or an absolute path. `cols` and `rows`
set the initial terminal size. Each binary frame is a chunk of the terminal's
byte stream in either direction, so `^C` is simply byte 3 and the terminal
driver turns it into a signal. Text frames from the client are control
messages, `{"resize": [columns, rows]}` and `{"signal": "INT"}`; the server
sends one text frame last, `{"exit": status}` or `{"signal": number}`, and a
session that could not be opened at all sends `{"error": message}` and closes
with 1011. The session is a session leader with the terminal as its
controlling one, claimed by the child rather than by `posix_spawn`'s file
actions so the order never depends on the kernel's. Closing the WebSocket
hangs the terminal up, and a session still running three seconds later is
killed with its group. Output is written one frame at a time and the next
read waits for it, so a client that cannot keep up slows the session down
instead of filling the worker's memory.

Two things on the Mac open this route rather than asking a client to speak
WebSocket itself. The VM window has **Diagnostics ▸ Debug Session** (⌥⌘T), a
terminal view on a session of its own, closed with the window. And
`{"t":"shell"}` on the machine's `vphone.sock` hands that connection to the
terminal. The end of that client's input reaches the terminal as a `^D`
rather than hanging it up, because `nc` and pipes shut their sending half as
soon as their input runs out, so a pipe into `nc -U` runs as a script and
still gets the session's last output; only a client gone altogether hangs the
terminal up. See `Skills/vphone-guest-control/references/guest-socket.md`.
Both go through the
VM process's own VSOCK connection, so neither needs `--api-listen` or a token.

A guest runs at most 8 interactive sessions and 16 scripts at once. Each one
is a process, and a script holds its place in the concurrent queue the rest
of the API shares for as long as its timeout allows, so the request past
either limit is refused outright — `{"error": …}` and close 1011 for
`/v1/shell`, `invalid_operation` for `script.eval` — rather than answered
slowly with everything else queued behind it.

The session's globals are `ObjC`, `api`, `fs`, `proc`, `console`, `print`
and `sleep`. `ObjC.use('NSProcessInfo')` and
`ObjC.classes.NSProcessInfo` both give a class, and methods are called by
name: an underscore stands for a colon (`setValue_forKey_(v, k)`), a bare
name takes one colon per argument, and a name written with colons is used as
it stands (`obj['setValue:forKey:'](../v, k)`). Dispatch is `NSInvocation` over
the method signature the runtime reports, so every method it can describe can
be called and an `NSException` arrives as a JavaScript error rather than a
crash. A string, a number and a date come back as themselves; everything
else, collections included, stays an object, because converting an `NSArray`
would hand back a copy of something a script asked for in order to mutate.
`$value` converts one when that is what was wanted, `$class` names the class
and `$isClass` says whether it is one. A JavaScript array or object passed
where an object is expected is converted on the way in. Three things are
deliberately not supported: struct arguments and returns, which would need
the encoding's layout read out (`frame`, `bounds` and `operatingSystemVersion`
raise a refusal that names the type), pointer arguments other than null, and
variadic methods, which the runtime cannot describe. An `alloc` comes back as
an object and never as a value, because an allocated `NSString` is a
placeholder that raises on anything but an initializer.

`api(method, params)` runs any method in this catalog in the session's own
process and returns its result, raising `code: message` if it fails. `fs.ls`,
`fs.read`, `fs.write` and `fs.stat` are the root-privileged file operations,
`proc.run(path, args, input)` runs one program and collects
`{status, signal, stdout, stderr}`, and `console.log` and `print` write to
the terminal, or into `output` for `script.eval`. `proc.run` is vphoned's,
not icli's: the probe launches nothing itself, so the session defines `proc`
over `api('proc.run', {path, args, input})`, which only a session answers.
There is no `exit()`; `.exit` leaves the REPL. In the REPL, `^C` abandons a
half-finished statement while a line is being read; while a statement runs,
it ends the session, which the WebSocket reports as `{"signal": 2}`.

This opens no privilege the API did not already have: the same connection can
already write any file as root and load a launch daemon. What it does change
is how directly that privilege is reached, so the host proxy's token and the
loopback checks are the whole of the protection, exactly as for every other
method. Nothing in the daemon's entitlements is granted per session; a
session is vphoned. The daemon does carry `dynamic-codesigning` so that
JavaScriptCore can use its JIT, and JSC falls back to its interpreter by
itself where that is refused, so a guest whose AMFI declines it still runs
scripts, more slowly.

`display.metrics {}` reports configuration metrics from one owned default-main
FrontBoard layout. It returns `available`, `source: "frontboard_default_main"`
and `reason`; when available it also returns `display_id`, `bounds`,
`reference_bounds` and `point_scale`. Bounds are zero-origin rectangles in
FrontBoard points. The identity must be a positive 32-bit integer, dimensions
and scale must be finite and positive, and the monitor must be unique.
Missing or invalid configuration returns `available: false` with a reason.
An unknown interface orientation does not prevent this read. The report does
not select a panel from CADisplay inventory, infer orientation from dimensions,
verify a screenshot's pixels or establish an input coordinate transform.
The observation uses the same bounded monitor lifecycle as `display.layout`.

`apps.launch` returns a PID and `frontmost_verified`. IcliKit 0.6.8 checks
RunningBoard's live focal assertion and accepts it only when one real app owns
it. iOS 26.6.2 uses `SuspendableRole-UIFocal`; older systems may use
`Workspace-ForegroundFocal`. The Home screen's widget renderer can also hold
`UIFocal`, so the Kit excludes it. Since icli 0.8.5 it also leaves out the
view services SpringBoard hosts in its own interface, such as the iPad Dock's
folder stack, which made the Home screen report
`com.apple.DocumentManager.DockFolderViewService`. They are tagged hidden
(`SBAppTags`), but so are apps such as Diagnostics. Since icli 1.2.1 such an
app is named when it is in front: FrontBoard holds an `AfterLife-Subordinate`
assertion on the hosted processes only (seen on iPadOS 26.4 and 27.0.1, iOS
27.3.1). When several apps hold the focal assertion, as with windows side by
side in iOS 27, the one with the `ForegroundFocal` jetsam priority wins. While
one app replaces another both hold it, so `apps.launch` waits for a verified
answer (`waitUntilFrontmost`). `apps.foreground` reports the Kit's `verified`
and `source` values. If no unique focal app can be confirmed,
a newly started process is reported with `frontmost_verified=false` and a
warning. A failed start or an already running app without foreground
confirmation remains an error. With a `url`, `apps.launch` waits the same way,
because FrontBoard answers before the app is in front, and reports what it
finds in `frontmost_verified`; up to 3.4.6 that field was always false then.

`apps.open_url` and `apps.launch` with a `url` open it in the app of
`bundle_id` through FrontBoard (icli 1.2: `-[FBSSystemService
openURL:application:options:clientPort:withResult:]`), which answers whether
the app opened. Until icli 1.2 this was LaunchServices' open operation, which
ends the same either way and, for an app that is not registered as a system
app, puts up iOS's "Open in “App”?" alert. vphoned stored an approval for
`approve: true` and otherwise answered "You must tap Open on the phone".
Checked on 2026-12-25 on iPadOS 26.4 and 27.0.1 with an app installed as a
user app, no approval stored: the old open put up the alert, the new one
hands the URL to the app at once, whether the app has to be started, is in the
background or in front. `approve` is still accepted and does nothing. An app
that is not installed and a locked guest are now errors with FrontBoard's
reason; Safari on a locked guest used to answer "URL launched" and stay
closed. FrontBoard does not compare the URL with the schemes the app declares.
Without `bundle_id` the URL goes to the default handler, and the alert still
comes up for such an app while the method answers success.

Upload accepts an optional octal `mode` query parameter (default `644`) and
creates missing parent directories. Download follows file symlinks, matching
the previous file browser behavior. Uploads write to a temporary file and
replace the destination only after the complete request body is written. The
daemon pauses socket reads while disk writes are pending and removes an
unfinished temporary file after a disconnect.

`POST /v1/rpc` accepts `{ "id": "...", "method": "device.snapshot",
"params": {} }`. JSON operations return
`{ "type": "response", "id": "...", "result": { ... } }` or
`{ "type": "response", "id": "...", "error": { "code": "...",
"message": "..." } }`. The WebSocket accepts the same request JSON and sends
the same response shape; requests may complete out of order, so clients
correlate them by `id`. The socket also sends
`{ "type": "event", "event": "...", "data": { ... } }`. The initial event is
`connected`; changes to screen, frontmost app, or low power mode emit
`device.state` (vphoned checks them every three seconds while an event socket
is open, and not at all otherwise), and completed operations emit
`operation.completed`. Ping frames
receive pong frames. JSON WebSocket frames are limited to 1 MiB after
fragment reassembly.

A command that fails can add fields to the error object (`command_failed`
from `apps.remove_system` carries `results`; `apfs.snapshot.delete` carries
`reason`, `errno` and `retryable`). The machine's `vphone.sock` passes them on:
its `rpc` verb answers `{"ok":true,"result":{…}}`, or `{"ok":false,
"error":"<message>","guest_error":{…}}` with vphoned's error object
unchanged in `guest_error`; `error` stays the message string. `vphone-launchpad-cli
guest rpc` prints that object as JSON on the last stderr line.

SwiftNIO handles parsing, upgrade, masking, and backpressure. IcliKit 0.7.0
owns general device operations. Each HTTP or WebSocket request runs independently
on a concurrent worker queue, so a stalled system service does not block HID,
file browsing, or unrelated requests. The host serializes the input events it
sends so touch and key sequences retain their order. State polling uses its own
worker queue. `power.low_power_mode` uses IcliKit's completion-based powerd
setter and verifies the resulting state. The vphone-specific IPA signing remains
in native Objective-C.
Keychain listings combine IcliKit's accessible Security.framework attributes
with its protected database metadata. They return no value data, and possible
duplicates remain visible because the two sources have no stable join key.
The VM GUI uses HTTP over
VSOCK 1339 directly; host TCP forwarding is opt-in. The former length-prefixed
VSOCK 1337 protocol and duplicate ObjC command handlers have been removed.
The 1338 virtual camera stream remains. Each frame's JSON header carries
`"cams"`: `[0]` (Back), `[1]` (Front) or `[0,1]`; a header without it means
`[0,1]`, and an invalid value drops that frame but keeps the connection.
mobile owns `/var/mobile/Media/SimulatedCamera`. vphoned opens that
directory, its two frame files (`vphone-vcam-frame.shm` for camera 0 and
`vphone-vcam-frame-front.shm` for camera 1) and its `vphone-vcam.log` log
with `openat` and `O_NOFOLLOW`. It opens the log once at startup. An entry that
is not a root-owned regular file with one link is removed and created again
exclusively. Only after that does vphoned resize, chmod or map it.
At startup, the host compares the signed daemon hash from `/v1/health`; an update is uploaded through HTTP,
verified by SHA-256, made executable, and activated through launchd restart.
This intentionally breaks compatibility with guests that still have the old
daemon: install a guest image carrying this vphoned build before using the new
host control client.
