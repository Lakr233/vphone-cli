#!/bin/zsh
# vphone-tier: build
# Checks that a stop nobody is asked about gets past any open alert or panel. Needs a login session, for the windows.
set -euo pipefail

tests="${0:a:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-stop-with-alert.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    -module-cache-path "$temporary/ModuleCache" \
    "$tests/StopWithAlertTests.swift" "$tests:h/UI/UserInterface/VPhoneAlert.swift" -o "$temporary/StopWithAlertTests"
failed=0
for name in none one-button choice queue panel app-modal plain-quit; do
    "$temporary/StopWithAlertTests" "$name" || failed=1
done
exit $failed
