# Sourced by the Bluetooth test runners. The code under test imports
# VPhoneCoreKit; a static module of that name built from just the Bluetooth
# sources and the two Process helpers they use stands in for the real one. It
# is rebuilt only when one of those sources is newer than the library.
# Sets root, devices and standin (the directory to pass to -I and -L).
root="$(cd "${0:a:h}/../../.." && pwd)"
devices="$root/VPhoneExecutable/VPhoneVirtualization/UI/HostDevices"
standin="$root/.build/corekit-standin"
() {
    local core="$root/VPhoneKit/VPhoneCoreKit"
    local sources=("$core"/Bluetooth/*.swift
        "$core/Process/VPhoneHostFilePermissions.swift"
        "$core/Process/VPhoneInvokingUser.swift")
    local library="$standin/libVPhoneCoreKit.a" source stale=0
    [[ -f $library ]] || stale=1
    for source in $sources; do [[ $source -nt $library ]] && stale=1; done
    (( stale )) || return 0
    mkdir -p "$standin"
    xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
        -target arm64-apple-macos15.0 -module-cache-path "$standin/module-cache" \
        -emit-module -emit-library -static -module-name VPhoneCoreKit \
        -emit-module-path "$standin/VPhoneCoreKit.swiftmodule" -o "$library" \
        $sources
}
