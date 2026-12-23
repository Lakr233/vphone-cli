#!/bin/zsh
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMaintenanceWarnings.swift" \
    "$launchpad/Tests/MaintenanceWarningsTests.swift" \
    -o "$temporary/maintenance-warnings-tests"
"$temporary/maintenance-warnings-tests" "$@"
