#!/bin/zsh
# vphone-tier: build
set -euo pipefail

# The USB backend imports VPhoneCoreKit; the shared stand-in module replaces
# the real one. No IOUSBHost code is compiled.
source "${0:a:h}/build-core-module.zsh"
out="$root/.build/usb-hci-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$standin/module-cache" \
    -I "$standin" -L "$standin" -lVPhoneCoreKit \
    "$devices/VPhoneUSBHCIBackend.swift" \
    "${0:a:h}/USBHCITests.swift" -o "$out/USBHCITests"
"$out/USBHCITests"
