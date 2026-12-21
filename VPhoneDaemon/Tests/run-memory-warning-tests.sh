#!/bin/zsh
set -euo pipefail

daemon="${0:a:h:h}"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-memory-warning.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    "$daemon/Daemon/GuestMethodSpec.swift" \
    "$daemon/Daemon/GuestPaging.swift" \
    "$daemon/Daemon/GuestMemoryWarning.swift" \
    "$daemon/Tests/MemoryWarningTests.swift" \
    -o "$temporary/memory-warning-tests"
"$temporary/memory-warning-tests"
