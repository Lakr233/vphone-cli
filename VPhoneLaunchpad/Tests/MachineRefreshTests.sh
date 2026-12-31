#!/bin/zsh
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachineRefresh.swift" \
    "$launchpad/Tests/MachineRefreshTests.swift" \
    -o "$temporary/machine-refresh-tests"
"$temporary/machine-refresh-tests" "$@"
zsh "${0:a:h}/MachineDiskMountsTests.sh" "$@"
