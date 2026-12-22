#!/bin/zsh
# vphone-tier: build
# Builds the device frame and the display container against a stand-in for the
# VM view, and checks every guest model's frame and its buttons.
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
display="$tests:h/UI/VirtualMachine"
machine="$repo/VPhoneKit/VPhoneCoreKit/VirtualMachine"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-device-frame.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

# The guest models need only the screen's configuration from the manifest.
{
    print 'public struct VPhoneVirtualMachineManifest {'
    /usr/bin/awk '/^    public struct ScreenConfig:/ { copying=1 } copying; copying && /^    }$/ { exit }' \
        "$machine/VPhoneVirtualMachineManifest.swift"
    print '}'
} > "$temporary/ScreenConfig.swift"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.2 \
    -module-cache-path "$temporary/ModuleCache" -emit-library -static -emit-module \
    -module-name VPhoneCoreKit -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    "$machine/VPhoneDisplayOrientation.swift" "$machine/VPhoneGuestDevice.swift" "$temporary/ScreenConfig.swift" \
    -o "$temporary/libVPhoneCoreKit.a"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -warnings-as-errors -target arm64-apple-macos15.2 \
    -module-cache-path "$temporary/ModuleCache" -I "$temporary" -L "$temporary" -lVPhoneCoreKit \
    "$tests/DeviceFrameTests.swift" "$display"/DeviceFrame/*.swift "$display/VPhoneDisplayContainerView.swift" \
    -o "$temporary/DeviceFrameTests"
"$temporary/DeviceFrameTests"
