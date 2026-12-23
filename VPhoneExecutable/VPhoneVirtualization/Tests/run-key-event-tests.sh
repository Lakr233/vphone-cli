#!/bin/zsh
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-key-events.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete \
    -module-cache-path "$temporary/ModuleCache" -emit-library -emit-module \
    -module-name VPhoneCoreKit -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    "$repo/VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneGuestKeyMap.swift" \
    -Xlinker -install_name -Xlinker '@rpath/libVPhoneCoreKit.dylib' \
    -o "$temporary/libVPhoneCoreKit.dylib"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -module-cache-path "$temporary/ModuleCache" -I "$temporary" -L "$temporary" -lVPhoneCoreKit \
    -Xlinker -rpath -Xlinker "$temporary" \
    "$tests/KeyEventTests.swift" "$tests:h/UI/UserInterface/VPhoneApplication.swift" \
    "$tests:h/UI/VPhoneHostKeyEvents.swift" \
    -o "$temporary/KeyEventTests"
"$temporary/KeyEventTests"
