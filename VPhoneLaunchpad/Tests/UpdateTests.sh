#!/bin/zsh
# vphone-tier: build
# Launchpad replacing itself, with two notarized releases: the older one is
# updated to the newer one in a temporary folder. Pass both zips to test
# without a network; otherwise they are downloaded. The user's Launchpad is not
# touched, and nothing is opened. An app another developer signed and Apple
# notarized, as the third argument, also shows that only the same Developer ID
# may replace a copy.
#   UpdateTests.sh [<3.3.3 zip> <3.4.0 zip> [<app>]]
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

/bin/mkdir "$temporary/work"
"$temporary/update-tests" "$zips[1]" "$zips[2]" "$temporary/work" "${zips[@]:2}"
