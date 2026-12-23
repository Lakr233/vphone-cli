#!/bin/zsh
# vphone-tier: build
# Checks that the forms of the machine windows keep their height whatever they show or is typed, what the HomePod form sends, and where a window opens.
set -euo pipefail
root="$(cd "${0:a:h}/../../.." && pwd)"
source "${0:a:h}/build-interface-module.zsh"
ui="$root/VPhoneExecutable/VPhoneVirtualization/UI/UserInterface"
out="$root/.build/form-height-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" \
    -I "$interfacekit" -L "$interfacekit" -lVPhoneInterfaceKit \
    "$ui/VPhoneLocalization.swift" \
    "$ui/GuestTools/VPhoneGuestToolController.swift" \
    "$ui/GuestTools/VPhoneGuestToolPlace.swift" \
    "$ui/GuestTools/VPhoneGuestToolsShared.swift" \
    "$ui/GuestTools/VPhoneGuestToolsWindowController.swift" \
    "$ui/GuestTools/VPhoneGuestClipboard"*.swift \
    "$ui/GuestTools/VPhoneGuestPreference"*.swift \
    "$ui/Panels/VPhoneCellular"*.swift \
    "$ui/Panels/Fold/"*.swift \
    "$ui/Panels/VPhonePanelShared.swift" \
    "$ui/Panels/Controls/"*.swift \
    "${0:a:h}/FormHeightTests.swift" -o "$out/FormHeightTests"
"$out/FormHeightTests" "$@"
