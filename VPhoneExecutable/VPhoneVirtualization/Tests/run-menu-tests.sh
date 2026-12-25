#!/bin/zsh
# vphone-tier: build
# Builds the machine window's menus against stand-ins for the VM and the guest
# connection, then checks their rows, shortcuts and titles, and the texts of the
# windows they open, in every language. No text may join information with a middle dot.
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
ui="$tests:h/UI"
core="$repo/VPhoneKit/VPhoneCoreKit"
catalog="$tests:h/Resources/Localizable.xcstrings"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-menus.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT
swift=(/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -warnings-as-errors
    -target arm64-apple-macos15.2 -module-cache-path "$temporary/ModuleCache")

# The guest models need only the screen's configuration from the manifest.
{
    print 'public struct VPhoneVirtualMachineManifest {'
    /usr/bin/awk '/^    public struct ScreenConfig:/ { copying=1 } copying; copying && /^    }$/ { exit }' \
        "$core/VirtualMachine/VPhoneVirtualMachineManifest.swift"
    print '    public struct NetworkConfig {'
    print '        public enum NetworkMode: String, Sendable { case nat, tunnel, off = "none" }'
    print '    }'
    print '}'
} > "$temporary/ScreenConfig.swift"
$swift -emit-library -static -emit-module -module-name VPhoneCoreKit \
    -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" -o "$temporary/libVPhoneCoreKit.a" \
    "$temporary/ScreenConfig.swift" \
    "$core"/VirtualMachine/{VPhoneGuestDevice,VPhoneDisplayOrientation,VPhoneCameraSource}.swift \
    "$core/Process/VPhoneProcessRunner.swift" "$core/Firmware/VPhoneInstallPackage.swift"

# Small types that live beside code these menus do not need.
declaration() {
    /usr/bin/awk -v start="^(public )?enum $1[: ]" '$0 ~ start { copying=1 } copying; copying && /^}$/ { exit }' "$2"
}
{
    print 'import AppKit'
    declaration VPhoneCameraRotation "$ui/HostDevices/VPhoneSystemCameraProducer.swift"
    declaration VPhoneGuestPanel "$ui/UserInterface/Panels/VPhoneGuestPanelsWindowController.swift"
    declaration VPhoneFoldPosition "$ui/UserInterface/Panels/Fold/VPhoneFoldModel.swift"
    for type in VPhoneTrackpadGestures VPhoneSecondaryClickHome VPhoneGuestMouseMode; do
        declaration "$type" "$ui/VirtualMachine/VPhoneVirtualMachineView+TouchAndDrop.swift"
    done
} > "$temporary/Extracted.swift"

# The strings are read from the bundle the executable is in.
contents="$temporary/MenuTests.bundle/Contents"
/bin/mkdir -p "$contents/MacOS" "$contents/Resources"
/usr/bin/xcrun xcstringstool compile "$catalog" --output-directory "$contents/Resources"
/usr/bin/plutil -create xml1 "$contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string com.vphone.menu-tests "$contents/Info.plist"
/usr/bin/plutil -insert CFBundleDevelopmentRegion -string en "$contents/Info.plist"

$swift -I "$temporary" -L "$temporary" -lVPhoneCoreKit -o "$contents/MacOS/MenuTests" \
    "$ui"/UserInterface/Menu/*.swift "$ui"/UserInterface/{VPhoneLocalization,VPhoneAlert}.swift \
    "$ui"/HostDevices/{VPhoneBatteryController,VPhoneSOCKS5Addon}.swift \
    "$ui/GuestCommunication/VPhoneBootstrapPackagesStatus.swift" \
    "$ui/UserInterface/Panels/Controls/VPhoneVisionOSImmersionModel.swift" \
    "$ui/VirtualMachine/VPhoneFrameRateDisplay.swift" "$ui/VirtualMachine/DeviceFrame/VPhoneDeviceFrameDisplay.swift" \
    "$temporary/Extracted.swift" "$tests"/{MenuStandIns,MenuTests,MiddleDots,SourceTexts,WindowTexts}.swift

vision="$(/usr/bin/awk '/static let visionOSCapabilities = \[/ { copying=1; next } copying && /\]/ { exit } copying' \
    "$repo/VPhoneDaemon/Daemon/GuestRuntimePlatform.swift" | /usr/bin/tr -d ' "\n')"
failed=0
for language in en zh-Hans ja ko vi; do
    "$contents/MacOS/MenuTests" "$catalog" "$vision" "$ui/UserInterface" "$repo/VPhoneKit/VPhoneInterfaceKit" -AppleLanguages "($language)" || failed=1
done
exit $failed
