#!/bin/zsh
set -euo pipefail

# Builds the guest-independent SSL killswitch state and RPC logic for the Mac.
# No SpringBoard, guest, dyld injection or TLS connection is used.
daemon="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-ssl-killswitch-tests.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

compiler=("${SWIFTC:-swiftc}")
[[ -x /usr/bin/xcrun ]] && compiler=(/usr/bin/xcrun --sdk macosx swiftc)

"${compiler[@]}" -swift-version 6 -parse-as-library -module-cache-path "$temporary/modules" \
    "$daemon/Daemon/GuestMethodSpec.swift" \
    "$daemon/Daemon/GuestPaging.swift" \
    "$daemon/Daemon/GuestSSLKillswitch.swift" \
    "$daemon/Tests/SSLKillswitchTests.swift" \
    -o "$temporary/ssl-killswitch-tests"

"$temporary/ssl-killswitch-tests"
