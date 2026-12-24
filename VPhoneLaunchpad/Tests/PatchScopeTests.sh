#!/bin/zsh
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

# The child process calls the kit's spawn; build just those files as the module.
/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library -module-name VPhoneCoreKit \
    -emit-module -emit-module-path "$temporary/VPhoneCoreKit.swiftmodule" \
    -emit-library -static -o "$temporary/libVPhoneCoreKit.a" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneDetachedProcess.swift" \
    "${launchpad:h}/VPhoneKit/VPhoneCoreKit/Process/VPhoneMachineLaunchLock.swift"

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library -I "$temporary" "$temporary/libVPhoneCoreKit.a" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLineReader.swift" \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadLauncherPolicy.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadChildProcess.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadCommandLine.swift" \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadFailureReason.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachine.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachineBinding.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachineSnapshot.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadPatchCatalog.swift" \
    "${launchpad:h}/VPhoneExecutable/VPhoneCommand/VPhonePatchKit/PatchSet/VPhonePatchTarget.swift" \
    "$launchpad/Tests/PatchScopeTests.swift" \
    -o "$temporary/patch-scope-tests"
"$temporary/patch-scope-tests" "$@"
