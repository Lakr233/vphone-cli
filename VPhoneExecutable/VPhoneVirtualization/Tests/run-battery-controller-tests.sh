#!/bin/zsh
# vphone-tier: build
set -euo pipefail

root="$(cd "${0:a:h}/../../.." && pwd)"
out="$root/.build/battery-controller-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" \
    "$root/VPhoneExecutable/VPhoneVirtualization/UI/HostDevices/VPhoneBatteryController.swift" \
    "${0:a:h}/BatteryControllerTests.swift" -o "$out/BatteryControllerTests"
"$out/BatteryControllerTests"
