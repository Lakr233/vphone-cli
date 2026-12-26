# System TLS pinning bypass

## Purpose and scope

`libsslbypass.dylib` lets an authorized tester intercept an app's HTTPS traffic
when the app uses the platform's usual certificate verification paths. It is
installed by the standard guest environment but is inert until explicitly
enabled. It changes no physical iPhone and no app or server on the host.

The bypass covers:

- `SSL_set_custom_verify` and `SSL_CTX_set_custom_verify` in BoringSSL, used by
  CFNetwork and many SDKs. While enabled, the supplied callback is replaced by
  one returning `ssl_verify_ok` with `SSL_VERIFY_NONE`.
- Synchronous `SecTrustEvaluateWithError` and legacy `SecTrustEvaluate`. While
  enabled, these report acceptance (`true`, or `errSecSuccess` with
  `kSecTrustResultProceed`).

The iOS 27.3 SDK does not export `SSL_set_verify` or `SSL_CTX_set_verify`, so
the dylib deliberately does not reference those symbols.

This is not a universal bypass. An app that separately compares certificate or
public-key bytes can still reject the intercepted chain after a trust call
succeeds. Custom TLS stacks, asynchronous trust APIs, certificate transparency,
mutual TLS, non-HTTP transports and anti-instrumentation need separate,
app-specific work. Use Husk's Frida instrumentation for those checks. Injection
currently targets executables inside `.app` bundles; unrelated daemons and XPC
services are not claimed as covered.

## Delivery and state

Both spawn hooks insert `/usr/lib/libsslbypass.dylib` beside SystemHook for app
processes. The dylib links only CoreFoundation, Security, BoringSSL and
libSystem. Its interposes are installed before the app binds those libraries.

At process construction the dylib reads
`/var/db/vphone/ssl-bypass.plist`. Only a Boolean `Enabled=true` turns the
replacements on. A missing, unreadable or malformed marker, a missing key, or a
non-Boolean value leaves every call passing through to the real implementation.
The marker is written atomically as XML with mode 0644 so app processes can read
it. The file persists across Save/Resume and reboot.

`security.ssl_killswitch` reports:

- `present`: the dylib is readable at `/usr/lib/libsslbypass.dylib`;
- `controllable`: this daemon provides the setter (lets clients distinguish the
  old read-only API);
- `enabled`: the validated persisted marker state, not proof that a particular
  app's traffic was bypassed.

`security.ssl_killswitch.set {enabled}` requires force and refuses when the
dylib is absent or `enabled` is not a JSON Boolean. A changed value is saved
before SpringBoard is restarted. The reply includes the saved state, `changed`
and, for a change, the respring result. Repeating the current state does not
respring. If SpringBoard fails to restart, the reply reports that error together
with the saved state; the caller must not hide either fact. A subsequent boot
applies the persisted state without another respring.

## Bundle and update path

The component is built for arm64e by `VPhoneGuestComponents/Makefile`, staged in
`Contents/Resources/guest-resources`, admitted by `ValidateBundle.sh`, and named
in both the host and guest environment-library lists. Consequently `cfw
install` installs it and `cfw update-environment` can deliver it to an existing
guest. Processes already running during an environment update cannot gain a
newly injected library retroactively; restart them or respring before relying
on availability.

## Checks

- `make -C VPhoneGuestComponents test-ssl-bypass` checks marker fail-closed
  behavior, BoringSSL callback replacement/pass-through, and real Security
  framework pass-through versus forced acceptance.
- `make -C VPhoneGuestComponents test-injection-environment` checks app target
  selection, insertion order, missing-library behavior and capacity.
- `zsh VPhoneDaemon/Tests/run-ssl-killswitch-tests.sh` checks status, strict
  input validation, unavailable guests, persistence, permissions, idempotent
  respring behavior and respring-error reporting.
- `zsh VPhoneDaemon/Tests/run-methods-tests.sh` checks the public method
  catalog and result schemas.

On 2026-12-26, `zsh scripts/build-bundle.zsh` completed and produced a signed
bundle containing the arm64e dylib. Live app/Burp verification was not performed:
the installed Launchpad accepts only 3.2.x bundles, while this implementation
was built from the current 3.4.x source. Replacing that working installation was
not part of the change. Live request evidence is still required before claiming
coverage of a particular app or guest image. Loading the dylib or reading
`enabled:true` is configuration evidence, not proof of a bypassed request.
