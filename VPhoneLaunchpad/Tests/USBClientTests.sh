#!/bin/zsh
set -euo pipefail

# Everything Launchpad does with the USB client except attaching a device: the
# real client only ever meets a server that never answers it. Pass the
# release's disk image to test without a network; otherwise it is downloaded
# from the author's release. Neither the user's Launchpad nor its folders are
# touched.

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

image="${1:-}"
if [[ -z "$image" ]]; then
    image="$temporary/usbip-0.1.0.dmg"
    /usr/bin/curl --fail --silent --show-error --location --proto '=https' --output "$image" \
        "https://github.com/karstx/usbip-macos/releases/download/v0.1.0/usbip-0.1.0.dmg"
fi

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library -module-name VPhoneCoreKit \
    -emit-module -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    -emit-library -static -o "$temporary/libVPhoneCoreKit.a" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneDetachedProcess.swift" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneMachineLaunchLock.swift" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneUSBClient.swift"

/usr/bin/xcrun clang -Wall -Werror -o "$temporary/fake-client" "$launchpad/Tests/USBClientFake.c"

# The app target's concurrency settings.
/usr/bin/xcrun swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -parse-as-library -I "$temporary" "$temporary/libVPhoneCoreKit.a" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadControl.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLineReader.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLauncherPolicy.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadChildProcess.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadCommandLine.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadFailureReason.swift" \
    "$launchpad/VPhoneLaunchpad/Control/VPhoneLaunchpadGuestSocket.swift" \
    "$launchpad/VPhoneLaunchpad/CoreBundle/VPhoneLaunchpadDownload.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachine.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachineBinding.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBClientCheck.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBClientInstaller.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBClientProblem.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBClientProcess.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBClientRelease.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBConnections.swift" \
    "$launchpad/VPhoneLaunchpad/USBConnection/VPhoneLaunchpadUSBService.swift" \
    "$launchpad/Tests/USBClientInstallTests.swift" \
    "$launchpad/Tests/USBClientConnectionTests.swift" \
    -o "$temporary/usb-client-tests"

/bin/mkdir "$temporary/work"
"$temporary/usb-client-tests" "$image" "$temporary/fake-client" "$temporary/work"
