#!/bin/zsh
set -euo pipefail

daemon="${0:a:h:h}"
tests="$daemon/Tests/VsockWrite"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-vsock-write-tests.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT

compiler=("${SWIFTC:-swiftc}")
if [[ -x /usr/bin/xcrun ]]; then
    compiler=(/usr/bin/xcrun --sdk macosx swiftc)
fi

flags=(-swift-version 6 -warnings-as-errors -module-cache-path "$temporary/modules" -I "$temporary" -L "$temporary")

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOCore \
    "$tests/NIOCoreStub.swift" -o "$temporary/libNIOCore.dylib"

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOHTTP1 \
    -lNIOCore "$tests/NIOHTTP1Stub.swift" -o "$temporary/libNIOHTTP1.dylib"

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOPosix \
    -lNIOCore "$tests/NIOPosixStub.swift" -o "$temporary/libNIOPosix.dylib"

"${compiler[@]}" "${flags[@]}" -parse-as-library \
    -lNIOCore -lNIOHTTP1 -lNIOPosix -Xlinker -rpath -Xlinker "$temporary" \
    "$daemon/Daemon/GuestVsockWriteLimiter.swift" \
    "$daemon/Daemon/GuestFileTransfer.swift" \
    "$tests/VsockWriteTests.swift" \
    -o "$temporary/vsock-write-tests"

"$temporary/vsock-write-tests"
