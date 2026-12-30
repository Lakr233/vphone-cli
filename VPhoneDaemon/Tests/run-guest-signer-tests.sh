#!/bin/zsh
set -euo pipefail

daemon="${0:a:h:h}"
repo="${daemon:h}"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-guest-signer.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT

typeset -a signer_sources=("$repo"/VPhoneExecutable/VPhoneCommand/VPhoneSign/**/*.swift)

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -module-name VPhoneSign \
    -emit-module -emit-module-path "$temporary/VPhoneSign.swiftmodule" \
    -emit-library -o "$temporary/libVPhoneSign.dylib" \
    -Xlinker -install_name -Xlinker @rpath/libVPhoneSign.dylib \
    "${signer_sources[@]}"

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -I "$temporary" \
    -L "$temporary" -lVPhoneSign \
    -Xlinker -rpath -Xlinker "$temporary" \
    "$daemon/Daemon/GuestSigner.swift" \
    "$repo/VPhoneExecutable/VPhoneCommand/VPhoneSignTests/VPhoneSignBlobs.swift" \
    "$daemon/Tests/GuestSignerTests.swift" \
    -o "$temporary/guest-signer-tests"

"$temporary/guest-signer-tests" "$repo/VPhoneExecutable/VPhoneCommand/VPhoneSignTestFixtures/Executables/hello-arm64"
