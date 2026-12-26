#!/bin/zsh
set -euo pipefail

daemon="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-process-usage-tests.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

# Guard against reintroducing sysctl(KERN_PROC_ALL / KERN_PROC_PID) in Native/.
if /usr/bin/grep -rnE 'KERN_PROC_(ALL|PID)' "$daemon/Native/vphoned_app_lookup.m" "$daemon/Native/vphoned_process.m"; then
    print -u2 "FAIL: vphoned_app_lookup.m and vphoned_process.m must use libproc instead of sysctl(KERN_PROC_*)"
    exit 1
fi

/usr/bin/xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
    -fsanitize=address,undefined \
    -I"$daemon/Native/Include" \
    "$daemon/Native/vphoned_process.m" \
    "$daemon/Tests/ProcessUsageTests.m" \
    -framework Foundation \
    -o "$temporary/process-usage-tests"

"$temporary/process-usage-tests"
