#!/bin/zsh
set -euo pipefail

# Builds GuestFileTransfer.swift with lightweight SwiftNIO boundary stubs and
# runs FileTransferTests.swift to verify 32 KiB chunking, deterministic HTTP
# head-before-body flushing, boundary-size byte identity, error cleanup, and
# descriptor lifecycle without needing a live guest or full Xcode build.

daemon="${0:a:h:h}"
tests="$daemon/Tests/FileTransfer"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-file-transfer-tests.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT

compiler=("${SWIFTC:-swiftc}")
if [[ -x /usr/bin/xcrun ]]; then
    compiler=(/usr/bin/xcrun --sdk macosx swiftc)
fi

extension=so
[[ $(uname -s) == Darwin ]] && extension=dylib

flags=(-swift-version 6 -warnings-as-errors -module-cache-path "$temporary/modules" -I "$temporary" -L "$temporary")

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOCore \
    "$tests/NIOCoreStub.swift" -o "$temporary/libNIOCore.$extension"

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOHTTP1 \
    -lNIOCore "$tests/NIOHTTP1Stub.swift" -o "$temporary/libNIOHTTP1.$extension"

"${compiler[@]}" "${flags[@]}" -emit-library -emit-module -module-name NIOPosix \
    -lNIOCore "$tests/NIOPosixStub.swift" -o "$temporary/libNIOPosix.$extension"

"${compiler[@]}" "${flags[@]}" -parse-as-library \
    -lNIOCore -lNIOHTTP1 -lNIOPosix -Xlinker -rpath -Xlinker "$temporary" \
    "$daemon/Daemon/GuestFileTransfer.swift" \
    "$tests/FileTransferTests.swift" \
    -o "$temporary/file-transfer-tests"

"$temporary/file-transfer-tests"
