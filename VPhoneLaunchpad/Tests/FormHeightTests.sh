#!/bin/zsh
# vphone-tier: build
# FormHeightTests.sh [language...]: takes every form of Launchpad through its
# states and fails when the height of its content changes. The default is every
# language of the catalogue, as the length of a text decides where it wraps.
# FORM_PICTURES=<folder> also draws each state, FORM_ONLY=<part of a name>
# runs one form. The windows stay off the screen.
set -euo pipefail
tests="${0:a:h}"
repo="${tests:h:h}"
launchpad="$repo/VPhoneLaunchpad"
source "$repo/VPhoneExecutable/VPhoneVirtualization/Tests/build-interface-module.zsh"
out="$repo/.build/form-height-tests"
app="$out/FormHeightTests.app/Contents"
mkdir -p "$out/objects" "$out/core" "$app/MacOS" "$app/Resources"

# VPhoneCoreKit without the file that needs ArgumentParser, but for the one
# type in it the rest of the kit uses.
boot="$repo/VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneBootCommand.swift"
planner="$out/core/BootPlanner.swift"
{ print "import Foundation"; sed -n '/^public enum VPhoneHypervisorBootPlanner/,/^}/p' "$boot"; } > "$planner.new"
cmp -s "$planner.new" "$planner" || mv "$planner.new" "$planner"
core=("$repo"/VPhoneKit/VPhoneCoreKit/**/*.swift)
core=(${core:#$boot} "$planner")
if [[ ! -f "$out/core/libVPhoneCoreKit.a" || -n "$(find $core -newer "$out/core/libVPhoneCoreKit.a")" ]]; then
    xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.0 \
        -module-cache-path "$out/module-cache" -emit-module -emit-library -static -module-name VPhoneCoreKit \
        -emit-module-path "$out/core/VPhoneCoreKit.swiftmodule" -o "$out/core/libVPhoneCoreKit.a" $core
fi

# The app itself, with the tests in place of its delegate and terminal.
sources=("$launchpad"/VPhoneLaunchpad/**/*.swift "$launchpad"/VPhoneLaunchpadShared/**/*.swift)
sources=(${sources:#*/(VPhoneLaunchpadAppDelegate|VPhoneLaunchpadTerminal).swift} "$tests"/FormHeight/*.swift)
{
    print "{ \"\": {\"swift-dependencies\": \"$out/objects/module.swiftdeps\"}"
    for file in $sources; do
        name="${file:t:r}"
        print ", \"$file\": {\"object\": \"$out/objects/$name.o\", \"swift-dependencies\": \"$out/objects/$name.swiftdeps\"}"
    done
    print "}"
} > "$out/files.json"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -default-isolation MainActor -D DEBUG \
    -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" -module-name VPhoneLaunchpad \
    -incremental -output-file-map "$out/files.json" -j 4 \
    -I "$interfacekit" -I "$out/core" -L "$interfacekit" -L "$out/core" -lVPhoneInterfaceKit -lVPhoneCoreKit \
    $sources -o "$app/MacOS/FormHeightTests"
xcrun xcstringstool compile "$launchpad/VPhoneLaunchpad/Localizable.xcstrings" -o "$app/Resources" >/dev/null
version="$(sed -n 's/^MARKETING_VERSION *= *//p' "$launchpad/Configuration/Version.xcconfig")"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.vphone.launchpad.form-height-tests</string>
<key>CFBundleExecutable</key><string>FormHeightTests</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleShortVersionString</key><string>$version</string>
</dict></plist>
PLIST
codesign --force --sign - "$out/FormHeightTests.app" 2>/dev/null

# A home of its own, so no setting or machine of the user is read.
home="$(mktemp -d)"
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/Library"
languages=("$@")
(( $# )) || languages=(en zh-Hans ja ko vi)
result=0
for language in $languages; do
    print -n "$language: "
    [[ -z ${FORM_PICTURES:-} ]] || mkdir -p "$FORM_PICTURES"
    HOME="$home" CFFIXED_USER_HOME="$home" "$app/MacOS/FormHeightTests" \
        -AppleLanguages "($language)" -NSAppSleepDisabled YES || result=1
done
exit $result
