[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Method discovery

`methods.list` takes no params and answers `{"methods": [...]}`: one object per
method, areas in dispatch order and methods within an area in the order the
catalog above lists them. Each object is `{name, description, params, result, force}`
(plus `force_action` when `force` is not `never`), where `params` is a list of
`{name, type, required, description}` in declaration order (`[]` for none).

`type` is the JSON type the method accepts: `string`, `integer` (a whole JSON
number), `number`, `boolean`, `array` or `object`; `any` when the method takes
more than one JSON type or reads the raw value. `required` is `true` only when
the key's absence alone makes the method fail; a key needed only in some
combinations is `false`. The dispatcher checks neither: `type` and `required`
are advisory (its admission step only filters keys by name), and each handler
keeps its own validation and error messages.

Each object also carries `result`, a list of `{name, type, required, open}`
for the keys the method's reply holds, sorted by name; hidden keys are
omitted, and `open: true` marks an open key. The `result` column of
`VPhoneDaemon/Tests/methods-catalog.tsv` is written by
`run-methods-tests.sh --write-results`, not by hand. `methods.list` is the authority for result shapes, and the
rest of this document does not restate them.

`force` is `"never"`, `"always"`, or `"when:<key>"` (`"when:kill"`), meaning
the method needs `"force": true` only when that param is true. `force` itself
is never listed as a param. The dispatcher enforces it before the method runs
and refuses with `force_required` and the same `Pass force: true to ...` message as before.

`description` (method and param) is one-line prose. `force_action` is the
phrase that completes "Pass force: true to ...", with `<...>` placeholders for
request values, and is present only when `force` is not `never`. A param also
carries `enum`, `default`, `minimum` and `maximum`, each only when the method
declares it; `minimum` and `maximum` are metadata and are not enforced.
`methods.list` is the authority for per-param prose, and this document does not
restate it.

**BREAKING:** a request with a param the method does not list now fails with
`invalid_param` (earlier versions dropped it silently). A client that sent extra
keys must send only listed keys. `force` is always admitted.

## Error object

`error` is `{code, message, hint?}`. BREAKING: `code` strings changed; callers
that matched `invalid_operation` or `invalid_request` must match the codes below.

| Code | Meaning |
| --- | --- |
| `invalid_param` | A param is missing, malformed, out of range, or not declared by the method. |
| `not_found` | The named target (file, app, process, service) or the method does not exist. |
| `unavailable` | The platform, OS or a component cannot do this. |
| `force_required` | A destructive call came without `"force": true`. |
| `permission` | The OS refused for lack of entitlement or access. |
| `invalid_operation` | Any other operation failure. |
| `already_done`, `location_services_off` | Existing codes, unchanged. |

`hint` is one line naming the fix, present only when the error has one (the key
is absent, never null). An unknown param fails with message `Unknown param: a, b`
(at most five names, then ` and N more`) and a hint such as
``Did you mean `x`? Valid params: p, q``; a method with no params says
`This method takes no params`. A missing `force: true` fails with `force_required`,
the usual `Pass force: true to ...` message, and hint
`Confirm with the user, then repeat the call with force: true`. An unknown method
fails with `not_found`, and its hint names the closest method when one is near.
Out-of-range and missing params are `invalid_param` and name the valid values or
range in the message or hint. A handler that used to answer success with a
whole-call `error` key (`device.ioreg`, `display.external.diagnostics`,
`display.external.status`) now throws a coded error.

To add a method, add a case to its area's `<Area>Method` enum
(`GuestAPI+<Area>.swift`) with its `spec`, handle it in that area's switch, and
add its row to `VPhoneDaemon/Tests/methods-catalog.tsv`;
`zsh VPhoneDaemon/Tests/run-methods-tests.sh` fails until all three agree. The
`result` column is generated: after declaring `result:`, run
`zsh VPhoneDaemon/Tests/run-methods-tests.sh --write-results`, which compiles
`MethodsHarness.swift` over the method enums and rewrites only that column.
