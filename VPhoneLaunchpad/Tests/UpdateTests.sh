#!/bin/zsh
# vphone-tier: build
# Launchpad replacing itself, with two notarized releases: the older one is
# updated to the newer one in a temporary folder. Pass both zips to test
# without a network; otherwise they are downloaded. The user's Launchpad is not
# touched or opened. An app another developer signed and Apple notarized, as the
# third argument, also shows that only the same Developer ID may replace a copy.
# The quit and relaunch are tried with a stand-in app that shows no window.
#   UpdateTests.sh [<3.3.3 zip> <3.4.0 zip> [<app>]]
#   UpdateTests.sh --cleanup-only   (offline, no app launched)
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

zips=("$@")
if (( ! $# )); then
    for version in 3.3.3 3.4.0; do
        zips+=("$temporary/vphone-launchpad-$version-notarized.zip")
        /usr/bin/curl --fail --silent --show-error --location --proto '=https' --output "$zips[-1]" \
            "https://github.com/Lakr233/vphone-cli/releases/download/$version/${zips[-1]:t}"
    done
fi

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library -module-name VPhoneCoreKit \
    -emit-module -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    -emit-library -static -o "$temporary/libVPhoneCoreKit.a" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneDetachedProcess.swift" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneMachineLaunchLock.swift"

# The app target's concurrency settings.
/usr/bin/xcrun swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -parse-as-library -I "$temporary" "$temporary/libVPhoneCoreKit.a" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLineReader.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLauncherPolicy.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadChildProcess.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadCommandLine.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadFailureReason.swift" \
    "$launchpad/VPhoneLaunchpad/CoreBundle/VPhoneLaunchpadDownload.swift" \
    "$launchpad/VPhoneLaunchpad/CoreBundle/VPhoneLaunchpadRelease.swift" \
    "$launchpad/VPhoneLaunchpad/Update/VPhoneLaunchpadUpdateInstaller.swift" \
    "$launchpad/VPhoneLaunchpad/Update/VPhoneLaunchpadUpdateRelease.swift" \
    "$launchpad/Tests/UpdateTests.swift" \
    -o "$temporary/update-tests"

if [[ ${1:-} == --cleanup-only ]]; then
    "$temporary/update-tests" --cleanup-only
    exit
fi

# Two versions of the stand-in, the second waiting to be swapped in.
/usr/bin/xcrun swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -parse-as-library -I "$temporary" "$temporary/libVPhoneCoreKit.a" \
    "$launchpad/VPhoneLaunchpad/Update/VPhoneLaunchpadRelaunch.swift" \
    "$launchpad/Tests/UpdateRelaunchTests.swift" \
    -o "$temporary/relaunch-tests"
log="$temporary/relaunch.log"
: > "$log"
for version in 1 2; do
    contents="$temporary/relaunch/$version/Relaunch.app/Contents"
    /bin/mkdir -p "$contents/MacOS"
    /bin/cp "$temporary/relaunch-tests" "$contents/MacOS/"
    /bin/cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.vphone.launchpad.relaunch-tests</string>
<key>CFBundleExecutable</key><string>relaunch-tests</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>LSUIElement</key><true/>
<key>RelaunchLog</key><string>$log</string>
</dict></plist>
PLIST
    /usr/bin/codesign --force --sign - "${contents:h}" 2>/dev/null
done
"$temporary/relaunch/1/Relaunch.app/Contents/MacOS/relaunch-tests" || true
for attempt in {1..60}; do
    [[ "$(/usr/bin/tail -1 "$log")" == "opened 2" ]] && break
    /bin/sleep 0.25
done
if [[ "$(<"$log")" != $'opened 1\nquits\nopened 2' ]]; then
    print -u2 "FAILED: the relaunch went: $(/usr/bin/tr '\n' ',' < "$log")"
    exit 1
fi
print "ok: the old copy quits with a sheet open and the new one opens"

/bin/mkdir "$temporary/work"
"$temporary/update-tests" "$zips[1]" "$zips[2]" "$temporary/work" "${zips[@]:2}"
