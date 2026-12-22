#!/bin/zsh
# vphone-tier: build
set -euo pipefail

tests="${0:a:h}"
root="$tests:h:h:h"
vm="$tests:h/UI/VirtualMachine"
products="$root/.build/XcodeBundle/Build/Products/Debug"
core="$root/.build/XcodeKit/Build/Products/Debug"
out="$(mktemp -d "${TMPDIR:-/tmp}/vphone-chrome.XXXXXX")"
trap '/bin/rm -rf "$out"' EXIT

# Use the package and CoreKit built by the VPhone Debug scheme.
xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete \
    -target arm64-apple-macos15.2 -module-cache-path "$root/.build/chrome-module-cache" \
    -I "$products" -I "$core" "$products/DeviceChromeKit.o" \
    "$core/libVPhoneCoreKit.a" "$core/ArgumentParser.o" "$core/ArgumentParserToolInfo.o" \
    "$vm/VPhoneDeviceChrome.swift" "$vm/VPhoneDisplayContainerView.swift" \
    "$tests/DeviceChromeTests.swift" -o "$out/DeviceChromeTests"
"$out/DeviceChromeTests"
cp -R "$products/VPhone.bundle/Contents/Resources/DeviceChromeKit_DeviceChromeKit.bundle" "$out/"
"$out/DeviceChromeTests"
