#!/bin/zsh
# vphone-tier: build
set -euo pipefail
root="$(cd "${0:a:h}/../../.." && pwd)"
source "${0:a:h}/build-interface-module.zsh"
ui="$root/VPhoneExecutable/VPhoneVirtualization/UI/UserInterface"
out="$root/.build/attitude-dial-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" \
    -I "$interfacekit" -L "$interfacekit" -lVPhoneInterfaceKit \
    "$ui/VPhoneLocalization.swift" \
    "$ui/GuestTools/VPhoneGuestToolController.swift" \
    "$ui/GuestTools/VPhoneGuestToolsShared.swift" \
    "$ui/Panels/Motion/"*.swift \
    "${0:a:h}/AttitudeDialTests.swift" -o "$out/AttitudeDialTests"
"$out/AttitudeDialTests" "$@"
