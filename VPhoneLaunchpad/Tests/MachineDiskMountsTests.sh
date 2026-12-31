#!/bin/zsh
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachineDiskMounts.swift" \
    "$launchpad/Tests/MachineDiskMountsTests.swift" \
    -o "$temporary/machine-disk-mounts-tests"
"$temporary/machine-disk-mounts-tests" "$@"
