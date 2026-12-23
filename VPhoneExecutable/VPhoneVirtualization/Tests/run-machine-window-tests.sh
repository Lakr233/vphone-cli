#!/bin/zsh
# vphone-tier: build
# Builds the machine window's controller against stand-ins for the machine and
# the guest, and checks its title bar and its sizes.
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
interface="$tests:h/UI/UserInterface"
display="$tests:h/UI/VirtualMachine"
machine="$repo/VPhoneKit/VPhoneCoreKit/VirtualMachine"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-machine-window.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

# The guest models need only the screen's configuration from the manifest.
{
    print 'public struct VPhoneVirtualMachineManifest {'
    /usr/bin/awk '/^    public struct ScreenConfig:/ { copying=1 } copying; copying && /^    }$/ { exit }' \
        "$machine/VPhoneVirtualMachineManifest.swift"
    print '}'
} > "$temporary/ScreenConfig.swift"
{
    print 'import Foundation'
    /usr/bin/awk '/^enum VPhoneFoldPosition:/ { copying=1 } copying; copying && /^}$/ { exit }' \
        "$interface/Panels/Fold/VPhoneFoldModel.swift"
} > "$temporary/FoldPosition.swift"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.2 \
    -module-cache-path "$temporary/ModuleCache" -emit-library -static -emit-module \
    -module-name VPhoneCoreKit -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    "$machine/VPhoneDisplayOrientation.swift" "$machine/VPhoneGuestDevice.swift" \
    "$machine/VPhoneHomePodDisplay.swift" "$temporary/ScreenConfig.swift" \
    -o "$temporary/libVPhoneCoreKit.a"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.2 \
    -module-cache-path "$temporary/ModuleCache" -I "$temporary" -L "$temporary" -lVPhoneCoreKit \
    "$tests/MachineWindowTests.swift" "$tests/MachineWindowFixture.swift" "$temporary/FoldPosition.swift" \
    "$interface/VPhoneVirtualMachineWindowController.swift" \
    "$interface/VPhoneVirtualMachineWindowController+Titlebar.swift" \
    "$display"/DeviceFrame/*.swift "$display/VPhoneDisplayContainerView.swift" \
    "$display/VPhoneFrameRateDisplay.swift" \
    -o "$temporary/MachineWindowTests"
"$temporary/MachineWindowTests"
