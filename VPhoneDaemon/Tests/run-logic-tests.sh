#!/bin/zsh
set -euo pipefail

# Builds the guest-independent vphoned sources with LogicTests.swift for the
# Mac and runs them: service profile lists and bookkeeping, the first-boot
# settle verdict, the device name rule, how a foldable is held, the
# pointer scroll parameters, the Irisin package a guest takes, the
# MobileGestalt answers vphoned adds, the value settings.set writes, the guest
# login shell rule, the screenshot crop, scale and encode, the
# verified-foreground outcomes, the lookup of an app that is not installed, the
# reason a failed text recognition gives. No guest is needed.

daemon="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-logic-tests.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

# The verified-foreground check imports IcliKit; the stub shared with the
# point-geometry runner stands in for it.
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -emit-library -emit-module -module-name IcliKit \
    -module-cache-path "$temporary/module-cache" \
    "$daemon/Tests/IcliForegroundStub.swift" -o "$temporary/libIcliKit.dylib"

/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -module-cache-path "$temporary/module-cache" -I "$temporary" -L "$temporary" -lIcliKit \
    -Xlinker -rpath -Xlinker "$temporary" \
    "$daemon/Daemon/GuestServiceProfile.swift" \
    "$daemon/Daemon/GuestFirstBootSettle.swift" \
    "$daemon/Daemon/GuestDeviceNameRule.swift" \
    "$daemon/Daemon/GuestFoldedDevice.swift" \
    "$daemon/Daemon/GuestPointerScroll.swift" \
    "$daemon/Daemon/GuestBootstrapProgram.swift" \
    "$daemon/Daemon/GuestProcessSpawnPolicy.swift" \
    "$daemon/Daemon/GuestProcessOutput.swift" \
    "$daemon/Daemon/GuestProcessSpool.swift" \
    "$daemon/Daemon/Bootstrap/GuestBootstrapPlatform.swift" \
    "$daemon/Daemon/Bootstrap/GuestBootstrapRecord.swift" \
    "$daemon/Daemon/Bootstrap/GuestBootstrapAccounts.swift" \
    "$daemon/Daemon/GuestLoginShellRule.swift" \
    "$daemon/Daemon/GuestSetupAssistantState.swift" \
    "$daemon/Daemon/GuestHomeViewDistancePolicy.swift" \
    "$daemon/Daemon/GuestMobileGestaltAnswers.swift" \
    "$daemon/Daemon/GuestSettingsValue.swift" \
    "$daemon/Daemon/GuestMethodSpec.swift" \
    "$daemon/Daemon/GuestScreenshotSizing.swift" \
    "$daemon/Daemon/GuestPaging.swift" \
    "$daemon/Daemon/GuestAPI+FilesApp.swift" \
    "$daemon/Daemon/GuestAPI+Foreground.swift" \
    "$daemon/Daemon/GuestElementRequest.swift" \
    "$daemon/Daemon/GuestAccessibilityRequest.swift" \
    "$daemon/Daemon/GuestTextRecognition.swift" \
    "$daemon/Tests/LogicTests.swift" \
    -o "$temporary/logic-tests"

# Objective-C stores an autoreleased error through `NSError **`. Taken through
# an UnsafeMutablePointer, Swift releases it once too often.
if /usr/bin/grep -rnE '(^|[^A-Za-z])UnsafeMutablePointer<NSError\?>' "$daemon/Daemon" --include='*.swift'; then
    print -u2 "take an NSError out parameter as AutoreleasingUnsafeMutablePointer<NSError?>"
    exit 1
fi

"$temporary/logic-tests"

# The environment library lists live in a guest-only source this runner cannot
# compile, so compare them to the host's by text: each of the four lists names
# libvphonebthci.dylib, and the daemon's lists match the host's.
host_environment="${daemon:h}/VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneGuestEnvironment.swift"
daemon_environment="$daemon/Daemon/GuestAPI+Environment.swift"
environment_list() {
    # The quoted .dylib names of the array whose declaration contains $2, sorted.
    /usr/bin/awk -v start="$2" '
        index($0, start) { collecting = 1 }
        collecting { line = $0; while (match(line, /"[^"]+\.dylib"/)) { print substr(line, RSTART + 1, RLENGTH - 2); line = substr(line, RSTART + RLENGTH) } }
        collecting && /\]/ { exit }
    ' "$1" | /usr/bin/sort
}
for pair in "libraries:environmentLibraries" "selectedLibraries:environmentSelectedLibraries"; do
    host_list="$(environment_list "$host_environment" "static let ${pair%%:*}")"
    daemon_list="$(environment_list "$daemon_environment" "static let ${pair##*:}")"
    for list in "$host_list" "$daemon_list"; do
        print -r -- "$list" | /usr/bin/grep -qx "libvphonebthci.dylib" \
            || { print "FAIL: $pair list lacks libvphonebthci.dylib"; exit 1 }
    done
    [[ "$host_list" == "$daemon_list" ]] || { print "FAIL: host and vphoned $pair lists differ"; exit 1 }
done
print "environment library lists agree and include libvphonebthci.dylib"

# The host writes the record that GuestTextRecognition reads.
host_models="${daemon:h}/VPhoneExecutable/VPhoneCommand/FirmwarePatcher/CustomFirmware/CustomFirmwareTextRecognitionModels.swift"
record="$(/usr/bin/sed -nE 's|.*static let journalPath = "([^"]+)".*|/\1|p' "$host_models")"
/usr/bin/grep -qF "static let recordPath = \"$record\"" "$daemon/Daemon/GuestTextRecognition.swift" \
    && /usr/bin/grep -qF 'root["LeftOut"] = journal.leftOut' "$host_models" \
    || { print "FAIL: host and vphoned disagree about the text recognition record"; exit 1 }
print "text recognition record agrees"
