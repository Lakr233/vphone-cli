#!/bin/zsh
set -euo pipefail

daemon="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-vsock-listener-tests.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

fakes=()
for call in socket bind listen recv close usleep; do
    fakes+=("-D$call=fake_$call")
done

${CC:-cc} -std=gnu11 -Wall -Wextra -Werror -fsanitize=address,undefined "${fakes[@]}" \
    "$daemon/Native/vphoned_vsock.c" "$daemon/Tests/VsockListenerTests.c" \
    -o "$temporary/vsock-listener-tests"

"$temporary/vsock-listener-tests"
