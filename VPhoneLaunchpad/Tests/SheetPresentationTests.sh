#!/bin/zsh
# vphone-tier: build
set -euo pipefail
repo="$(cd "${0:a:h}/../.." && pwd)"
source "$repo/VPhoneExecutable/VPhoneVirtualization/Tests/build-interface-module.zsh"
out="$repo/.build/sheet-presentation-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" \
    -I "$interfacekit" -L "$interfacekit" -lVPhoneInterfaceKit \
    "$repo/VPhoneLaunchpad/VPhoneLaunchpad/Application/VPhoneLaunchpadPresentation.swift" \
    "${0:a:h}/SheetPresentationTests.swift" -o "$out/SheetPresentationTests"
"$out/SheetPresentationTests"
