#!/bin/zsh
# vphone-tier: build
set -euo pipefail

# The HCI server and the Bluetooth sources import VPhoneCoreKit; the shared
# stand-in module replaces the real one.
source "${0:a:h}/build-core-module.zsh"
out="$root/.build/hci-server-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$standin/module-cache" \
    -I "$standin" -L "$standin" -lVPhoneCoreKit \
    "$devices/VPhoneBluetoothHCIServer.swift" \
    "$devices/VPhoneSerialHCIBackend.swift" \
    "$devices/VPhoneTCPHCIBackend.swift" \
    "$devices/VPhoneGuestWebSocket.swift" \
    "${0:a:h}/HCIServerTests.swift" -o "$out/HCIServerTests"
"$out/HCIServerTests" "$@"
