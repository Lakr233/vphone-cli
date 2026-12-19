#!/bin/zsh
# vphone-tier: build
set -euo pipefail

root="$(cd "${0:a:h}/../../.." && pwd)"
configuration="${CONFIGURATION:?}"
bundle="${TARGET_BUILD_DIR:?}/${FULL_PRODUCT_NAME:?}"
macos="$bundle/Contents/MacOS"
resources="$bundle/Contents/Resources"
# VPhonePatchKit is the patch API. vphone-cli links it, and patch sets resolve
# against this one copy rather than statically linking a second disassembler.
frameworks="$bundle/Contents/Frameworks"
# Host programs run from Contents/MacOS. Everything installed into the guest
# lives in guest-resources and never runs on the Mac.
guest="$resources/guest-resources"
location_app="$bundle/Contents/Helpers/VPhoneLocation.app"

# Build prefix mapping list for a nested project so its shared SourcePackages
# (if any) maps to /^spm, its DerivedData maps to /^dd, the repo root maps to
# /^wt, and any extra caller mappings are kept.
nested_prefix_mappings() {
    local dd="$1"
    local outer="${2:-}"
    local -a mappings=()
    if [[ -n "${VPHONE_CLONED_SOURCE_PACKAGES_PATH:-}" ]]; then
        mappings+=("${VPHONE_CLONED_SOURCE_PACKAGES_PATH}=/^spm")
    fi
    if [[ -n "$dd" ]]; then
        mappings+=("${dd}=/^dd")
    fi
    mappings+=("${root}=/^wt")
    local tok
    for tok in ${=outer}; do
        if [[ "$tok" == *'=/^spm' || "$tok" == *'=/^dd' || "$tok" == "${root}=/^wt" ]]; then
            continue
        fi
        mappings+=("$tok")
    done
    print -r -- "${(j: :)mappings}"
}

# Xcode exports the bundle target's SDK and package paths to build phases. Nested
# xcodebuild must resolve each project's own graph, especially the iOS daemon.
build_project() {
    local dd=""
    local i=1
    while (( i <= $# )); do
        if [[ "${argv[i]}" == "-derivedDataPath" ]] && (( i < $# )); then
            dd="${argv[i+1]}"
            (( i += 2 ))
            continue
        fi
        (( ++i ))
    done

    local -a extra_flags=()
    if [[ -n "${VPHONE_CLONED_SOURCE_PACKAGES_PATH:-}" ]]; then
        extra_flags+=(-clonedSourcePackagesDirPath "$VPHONE_CLONED_SOURCE_PACKAGES_PATH" -onlyUsePackageVersionsFromResolvedFile)
    fi
    if [[ -n "${VPHONE_PACKAGE_CACHE_PATH:-}" ]]; then
        extra_flags+=(-packageCachePath "$VPHONE_PACKAGE_CACHE_PATH")
    fi
    if [[ -n "${VPHONE_XCODE_JOBS:-}" ]]; then
        extra_flags+=(-jobs "$VPHONE_XCODE_JOBS")
    fi

    local -a extra_settings=()
    local setting value
    for setting in \
        COMPILATION_CACHE_ENABLE_CACHING \
        COMPILATION_CACHE_CAS_PATH \
        COMPILATION_CACHE_LIMIT_SIZE \
        COMPILATION_CACHE_LIMIT_PERCENT \
        COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS \
        SWIFT_ENABLE_PREFIX_MAPPING \
        SWIFT_ENABLE_PROJECT_PREFIX_MAPPING \
        CLANG_ENABLE_PREFIX_MAPPING \
        CLANG_ENABLE_PROJECT_PREFIX_MAPPING \
        COMPILER_INDEX_STORE_ENABLE \
        INDEX_ENABLE_DATA_STORE \
        GCC_GENERATE_DEBUGGING_SYMBOLS
    do
        value="${(P)setting:-}"
        if [[ -n "$value" ]]; then
            extra_settings+=("${setting}=${value}")
        fi
    done

    if [[ "${SWIFT_ENABLE_PREFIX_MAPPING:-}" == "YES" ]]; then
        extra_settings+=("SWIFT_OTHER_PREFIX_MAPPINGS=$(nested_prefix_mappings "$dd" "${SWIFT_OTHER_PREFIX_MAPPINGS:-}")")
    fi
    if [[ "${CLANG_ENABLE_PREFIX_MAPPING:-}" == "YES" ]]; then
        extra_settings+=("CLANG_OTHER_PREFIX_MAPPINGS=$(nested_prefix_mappings "$dd" "${CLANG_OTHER_PREFIX_MAPPINGS:-}")")
    fi

    /usr/bin/env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
        PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"} \
        ${SWIFTPM_NETRC_DATA:+"SWIFTPM_NETRC_DATA=$SWIFTPM_NETRC_DATA"} \
        ${SWIFTPM_MIRROR_CONFIG:+"SWIFTPM_MIRROR_CONFIG=$SWIFTPM_MIRROR_CONFIG"} \
        /usr/bin/xcodebuild -hideShellScriptEnvironment "${extra_flags[@]}" "$@" "${extra_settings[@]}"
}

build_project -project "$root/VPhoneExecutable/VPhoneCommand/VPhoneRestore/VPhoneRestore.xcodeproj" \
    -scheme VPhoneRestore -configuration "$configuration" \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$root/.build/XcodeRestore" CODE_SIGNING_ALLOWED=NO build

build_project -project "$root/VPhoneExecutable/VPhoneCommand/VPhoneCommand.xcodeproj" \
    -scheme VPhoneCommand -configuration "$configuration" \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$root/.build/XcodeCommand" CODE_SIGNING_ALLOWED=NO build

# Select the device SDK and product suffix explicitly so SwiftPM paths stay iOS
# even when Xcode only offers host destinations without a simulator runtime.
build_project -project "$root/VPhoneDaemon/VPhoneDaemon.xcodeproj" \
    -scheme vphoned -configuration "$configuration" \
    -sdk iphoneos \
    -derivedDataPath "$root/.build/XcodeDaemon" \
    ARCHS="arm64 arm64e" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    SUPPORTS_MACCATALYST=NO EFFECTIVE_PLATFORM_NAME=-iphoneos build

# Apple TV and HomePod guests run vphoned built against the AppleTVOS SDK, so
# its `#if os(tvOS)` branches and IcliKit's are the tvOS ones. That SDK has no
# IOKit.framework though tvOS ships one with the same exports, so the build
# links against the iPhoneOS SDK's IOKit headers and stub, targeted at tvOS.
tvos_frameworks="$root/.build/XcodeDaemon/tvos-frameworks"
iphoneos_iokit="$(/usr/bin/xcrun --sdk iphoneos --show-sdk-path)/System/Library/Frameworks/IOKit.framework/Versions/A"
/bin/rm -rf "$tvos_frameworks"
/bin/mkdir -p "$tvos_frameworks/IOKit.framework"
/bin/cp -R "$iphoneos_iokit/Headers" "$tvos_frameworks/IOKit.framework/Headers"
# Xcode 27's iPhoneOS SDK adds arm64e.x1; tvOS has arm64 and arm64e alone.
/usr/bin/sed -E -e 's/, *arm64e?\.[a-z0-9]+-ios//g' -e 's/arm64e?-ios/arm64-tvos, arm64e-tvos/' \
    "$iphoneos_iokit/IOKit.tbd" > "$tvos_frameworks/IOKit.framework/IOKit.tbd"
if ! /usr/bin/grep -q 'arm64-tvos' "$tvos_frameworks/IOKit.framework/IOKit.tbd" ||
    /usr/bin/grep -q -- '-ios[] ,]' "$tvos_frameworks/IOKit.framework/IOKit.tbd"; then
    print -u2 -- "Could not target the iPhoneOS SDK's IOKit.tbd at tvOS"
    exit 1
fi
build_project -project "$root/VPhoneDaemon/VPhoneDaemon.xcodeproj" \
    -scheme vphoned -configuration "$configuration" \
    -sdk appletvos \
    -derivedDataPath "$root/.build/XcodeDaemon" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    SUPPORTS_MACCATALYST=NO EFFECTIVE_PLATFORM_NAME=-appletvos \
    FRAMEWORK_SEARCH_PATHS="$tvos_frameworks" build

build_project -project "$root/VPhoneExecutable/VPhoneEscalator/VPhoneEscalator.xcodeproj" \
    -scheme VPhoneEscalator -configuration "$configuration" \
    -derivedDataPath "$root/.build/XcodeAMFIAllow" \
    ARCHS="arm64e arm64e.x1" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build

guest_jobs="${VPHONE_XCODE_JOBS:-$(/usr/sbin/sysctl -n hw.ncpu)}"
/usr/bin/make -j"$guest_jobs" -C "$root/VPhoneGuestComponents" OUT="$root/.build/guest-components" all

command_products="$root/.build/XcodeCommand/Build/Products/$configuration"
daemon_products="$root/.build/XcodeDaemon/Build/Products/$configuration-iphoneos"
tvos_daemon_products="$root/.build/XcodeDaemon/Build/Products/$configuration-appletvos"
amfi_products="$root/.build/XcodeAMFIAllow/Build/Products/$configuration"
guest_products="$root/.build/guest-components/stage"

# The 26.x guest Swift runtimes lack this symbol, and Swift 6.4 can import it
# strongly even when vphoned targets iOS 15, causing a dyld crash loop.
for daemon in "$daemon_products/vphoned" "$tvos_daemon_products/vphoned"; do
    if /usr/bin/nm -u "$daemon" | /usr/bin/grep -q '_swift_initBorrow'; then
        print -u2 -- "${daemon#$root/} requires _swift_initBorrow, which is unavailable on 26.x guests"
        exit 1
    fi
done

/bin/rm -rf "$macos" "$resources"
/bin/mkdir -p "$macos" "$guest" "$frameworks"
/bin/rm -rf "$frameworks/VPhonePatchKit.framework"
/bin/cp -R "$command_products/VPhonePatchKit.framework" "$frameworks/VPhonePatchKit.framework"
/bin/cp "$TARGET_BUILD_DIR/vphone-vm" "$macos/vphone-vm"
/bin/cp "$TARGET_BUILD_DIR/vphone-hv" "$macos/vphone-hv"
# The terminal window's resources. libghostty is a static library, so nothing
# is embedded for it, but GhosttyTerminal reads its Ghostty directory and its
# compiled terminfo through Bundle.module. That searches Bundle.main's
# resources and then its root, and for vphone-vm Bundle.main is VPhone.bundle,
# not Contents/MacOS, so a copy beside the executable is never found. Without
# this the window traps the moment a session is opened.
/bin/cp -R "$TARGET_BUILD_DIR/GhosttyKit_GhosttyTerminal.bundle" \
    "$resources/GhosttyKit_GhosttyTerminal.bundle"
/bin/cp "$command_products/vphone-cli" "$macos/vphone-cli"
/bin/cp "$amfi_products/vphone-escalator" "$macos/vphone-escalator"
# kmutil of another macOS, inserted into its ad hoc signed copy to link a
# kernelcache mix as the user (KernelCollectionToolchain). Universal arm64e +
# arm64e.x1 when Xcode supports arm64e.x1, so M6 / macOS 27 X1-only hosts can
# run their arm64e.x1 kmutil slice too.
kmutil_shim_archs=(-arch arm64e)
kmutil_shim_probe="${TMPDIR:-/tmp}/vp-kmutil-shim-x1.$$.o"
if /usr/bin/xcrun clang -arch arm64e.x1 -x c -c /dev/null -o "$kmutil_shim_probe" 2>/dev/null; then
    kmutil_shim_archs+=(-arch arm64e.x1)
fi
/bin/rm -f "$kmutil_shim_probe"
/usr/bin/xcrun clang "${kmutil_shim_archs[@]}" -dynamiclib -O2 -Wall -Werror -mmacosx-version-min=15.0 \
    -install_name @rpath/libvphone-kmutil-shim.dylib \
    -o "$macos/libvphone-kmutil-shim.dylib" \
    "$root/VPhoneExecutable/VPhoneCommand/VPhoneKmutilShim/VPhoneKmutilShim.c"
/bin/cp "$daemon_products/vphoned" "$guest/vphoned"
/bin/cp "$tvos_daemon_products/vphoned" "$guest/vphoned-tvos"
# Watch guests still run the iOS daemon marked watchOS: watchOS 8 is iOS 15's
# release.
daemon_sdk="$(/usr/bin/otool -l "$guest/vphoned" | /usr/bin/awk '
    /LC_BUILD_VERSION/ { found = 1 }
    found && $1 == "sdk" && sdk == "" { sdk = $2 }
    END { if (sdk == "") exit 1; print sdk }
')"
/usr/bin/xcrun vtool -set-build-version watchos 8.0 "$daemon_sdk" -replace -output "$guest/vphoned-watchos" "$guest/vphoned"
# iOS before 26 needs Span's back-deployment library. Keep /usr/lib/swift
# first so newer guests use their system implementation; only the iOS daemon
# gets this private fallback. The TV and watch daemons above have none.
guest_compatibility_library="$(/usr/bin/xcrun swift-stdlib-tool --print \
    --scan-executable "$guest/vphoned" --platform iphoneos | \
    /usr/bin/grep '/libswiftCompatibilitySpan.dylib$')"
/bin/cp "$guest_compatibility_library" "$guest/libswiftCompatibilitySpan.dylib"
/usr/bin/install_name_tool -add_rpath /usr/lib/vphone "$guest/vphoned"
/bin/cp "$guest/vphoned" "$guest/vphoned-visionos"
/usr/bin/codesign --force --sign - "$guest/libswiftCompatibilitySpan.dylib"
/bin/cp "$root/VPhoneDaemon/Configuration/vphoned.plist" "$guest/vphoned.plist"
/bin/cp "$guest_products/launchhook/launchdhook-vphone.dylib" "$guest/launchdhook-vphone.dylib"
/bin/cp "$guest_products/systemhook/SystemHook-vphone.dylib" "$guest/SystemHook-vphone.dylib"
/bin/cp "$guest_products/camfix/libcamfix.dylib" "$guest/libcamfix.dylib"
/bin/cp "$guest_products/camfix/libcamfix.plist" "$guest/libcamfix.plist"
/bin/cp "$guest_products/vcamcaptured/libvcamcaptured.dylib" "$guest/libvcamcaptured.dylib"
/bin/cp "$guest_products/vcamcaptured/libvcamcaptured.plist" "$guest/libvcamcaptured.plist"
/bin/cp "$guest_products/misfix/libmisfix.dylib" "$guest/libmisfix.dylib"
/bin/cp "$guest_products/misfix/libmisfix.plist" "$guest/libmisfix.plist"
/bin/cp "$guest_products/hapticsfix/libhapticsfix.dylib" "$guest/libhapticsfix.dylib"
/bin/cp "$guest_products/videodecode/libvphonevideodecode.dylib" "$guest/libvphonevideodecode.dylib"
/bin/cp "$guest_products/batteryhealthfix/libbatteryhealthfix.dylib" "$guest/libbatteryhealthfix.dylib"
/bin/cp "$guest_products/devicehubfix/libdevicehubfix.dylib" "$guest/libdevicehubfix.dylib"
/bin/cp "$guest_products/devicename/libdevicename.dylib" "$guest/libdevicename.dylib"
/bin/cp "$guest_products/prefsfix/libprefsfix.dylib" "$guest/libprefsfix.dylib"
/bin/cp "$guest_products/signinfix/libsigninfix.dylib" "$guest/libsigninfix.dylib"
/bin/cp "$guest_products/ios17desktop/libvphoneios17desktop.dylib" "$guest/libvphoneios17desktop.dylib"
/bin/cp "$guest_products/ios16migration/libvphoneios16migration.dylib" "$guest/libvphoneios16migration.dylib"
/bin/cp "$guest_products/ios16desktop/libvphoneios16desktop.dylib" "$guest/libvphoneios16desktop.dylib"
/bin/cp "$guest_products/gyroscope/libvphonegyro.dylib" "$guest/libvphonegyro.dylib"
/bin/cp "$guest_products/accelerometer/libvphoneaccelerometer.dylib" "$guest/libvphoneaccelerometer.dylib"
/bin/cp "$guest_products/hinge/libvphonehinge.dylib" "$guest/libvphonehinge.dylib"
/bin/cp "$guest_products/bthci/libvphonebthci.dylib" "$guest/libvphonebthci.dylib"
/bin/cp "$guest_products/foldguard/libvphonefoldguard.dylib" "$guest/libvphonefoldguard.dylib"
/bin/cp "$guest_products/folddisplay/libvphonefolddisplay.dylib" "$guest/libvphonefolddisplay.dylib"
/bin/cp "$guest_products/attitude/libvphoneattitude.dylib" "$guest/libvphoneattitude.dylib"
/bin/cp "$guest_products/cryptexstaging/libvphonecryptexstaging.dylib" "$guest/libvphonecryptexstaging.dylib"
/bin/cp "$guest_products/homepodpersona/libvphoneinstallpersona.dylib" "$guest/libvphoneinstallpersona.dylib"
/bin/cp "$guest_products/visionosipc/libvphonevisionosipc.dylib" "$guest/libvphonevisionosipc.dylib"
/bin/cp "$guest_products/homepodmisfix/libvphonehomepodmisfix.dylib" "$guest/libvphonehomepodmisfix.dylib"
/bin/cp "$guest_products/homepoddisplay/libvphonehomepoddisplay.dylib" "$guest/libvphonehomepoddisplay.dylib"
/bin/cp "$guest_products/homeview/libvphonehomeview.dylib" "$guest/libvphonehomeview.dylib"
/bin/cp "$guest_products/tvsetupfocus/libvphonetvsetupfocus.dylib" "$guest/libvphonetvsetupfocus.dylib"
/bin/cp "$guest_products/homepodsetup/vphone-homepod-setup" "$guest/vphone-homepod-setup"
/bin/cp "$guest_products/homepodsetup/com.vphone.homepod-setup.plist" "$guest/com.vphone.homepod-setup.plist"
/bin/cp "$guest_products/visionospreferences/vphone-visionos-preferences" "$guest/vphone-visionos-preferences"
/bin/cp "$guest_products/visionospreferences/com.vphone.visionos-preferences.plist" "$guest/com.vphone.visionos-preferences.plist"
/bin/cp "$guest_products/gpu/libAppleParavirtCompilerPluginIOGPUFamily.dylib" \
    "$guest/libAppleParavirtCompilerPluginIOGPUFamily.dylib"
# The HAL plugin is a bundle, signed whole by the Makefile; copied as a tree so
# its _CodeSignature still matches.
/bin/cp -R "$guest_products/virtiosound/VPhoneVirtIOSound.driver" "$guest/VPhoneVirtIOSound.driver"

# The commit this bundle was built from, shown in vphone-vm's app menu next to
# CFBundleShortVersionString and CFBundleVersion. A tree with uncommitted
# tracked changes is marked dirty. Outside a git checkout the key is removed,
# so an incremental build never keeps a stale hash.
info_plist="$bundle/Contents/Info.plist"
if build_hash="$(/usr/bin/git -C "$root" rev-parse --verify --short HEAD 2>/dev/null)"; then
    if [[ -n "$(/usr/bin/git -C "$root" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
        build_hash+="-dirty"
    fi
    /usr/bin/plutil -replace VPhoneBuildHash -string "$build_hash" "$info_plist"
else
    /usr/bin/plutil -remove VPhoneBuildHash "$info_plist" 2>/dev/null || true
fi

# The boot ROM new machines copy (vm new), with the licences it is
# distributed under. Checked in prebuilt; see Resources/OpenAVB/README.md.
/bin/mkdir -p "$resources/OpenAVB"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/OpenAVB/OpenAVB.bin" \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/OpenAVB/LICENSE" \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/OpenAVB/APSL-2.0.txt" \
    "$resources/OpenAVB/"

# The SEP ROM new machines copy, with its licence. Checked in prebuilt; see
# Resources/OpenSEP/README.md.
/bin/mkdir -p "$resources/OpenSEP"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/OpenSEP/OpenSEP.bin" \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/OpenSEP/LICENSE" \
    "$resources/OpenSEP/"

# Patch presets. Prewritten plists, read by vphone-cli at patch time to decide
# which declared patches apply. Nothing generates or edits these.
/bin/mkdir -p "$resources/patches_presets"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/patches_presets/"*.plist \
    "$resources/patches_presets/"
# What `fw patch` rebuilds a research board kernelcache from; see its README.
/bin/rm -rf "$resources/kernelcache_recipes"
/bin/cp -R "$root/VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes" "$resources/"

# Native KDK extraction ports MIT-licensed reference algorithms.
/bin/mkdir -p "$resources/Licenses"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/Licenses/"Dynamic-*.txt "$resources/Licenses/"
/bin/cp "$root/LICENSE" "$resources/Licenses/vphone-cli.txt"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/Licenses/Swift-Apache-2.0-with-Runtime-Library-Exception.txt" "$resources/Licenses/"
/bin/cp "$root/VPhoneExecutable/VPhoneCommand/FirmwarePatcher/KernelCache/KDK/LICENSE" \
    "$resources/Licenses/native-kdk-MIT.txt"
if [[ -n "${VPHONE_CLONED_SOURCE_PACKAGES_PATH:-}" ]]; then
    virt_packages="$VPHONE_CLONED_SOURCE_PACKAGES_PATH"
    command_packages="$VPHONE_CLONED_SOURCE_PACKAGES_PATH"
    daemon_packages="$VPHONE_CLONED_SOURCE_PACKAGES_PATH"
    restore_packages="$VPHONE_CLONED_SOURCE_PACKAGES_PATH"
else
    virt_packages="${BUILD_DIR:h:h}/SourcePackages"
    command_packages="$root/.build/XcodeCommand/SourcePackages"
    daemon_packages="$root/.build/XcodeDaemon/SourcePackages"
    restore_packages="$root/.build/XcodeRestore/SourcePackages"
fi
"$root/scripts/stage-package-notices.zsh" "$resources/Licenses/packages" \
    "$root/VPhoneExecutable/VPhoneVirtualization/VPhoneVirtualization.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" "$virt_packages" \
    "$root/VPhoneExecutable/VPhoneCommand/VPhoneCommand.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" "$command_packages" \
    "$root/VPhoneDaemon/VPhoneDaemon.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" "$daemon_packages" \
    "$root/VPhoneExecutable/VPhoneCommand/VPhoneRestore/VPhoneRestore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" "$restore_packages"
for component in MobileRecoveryCore MobileRestoreCore; do
    /bin/mkdir -p "$resources/Licenses/vendor/$component"
    /bin/cp "$root/VPhoneExecutable/VPhoneCommand/VPhoneRestore/$component/COPYING" \
        "$resources/Licenses/vendor/$component/COPYING"
done
/bin/mkdir -p "$resources/Licenses/vendor/VPhoneEscalator"
/bin/cp "$root/VPhoneExecutable/VPhoneEscalator/VPhoneEscalator/LICENSE" \
    "$resources/Licenses/vendor/VPhoneEscalator/LICENSE"

"${0:a:h}/SyncStrings.sh"
/usr/bin/xcrun xcstringstool compile \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/Localizable.xcstrings" \
    --output-directory "$resources"
# The microphone prompt names this bundle, and reads its text from here.
/usr/bin/xcrun xcstringstool compile \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/InfoPlist.xcstrings" \
    --output-directory "$resources"

# locationd ignores a client inside a generic bundle, so vphone-vm reads the
# host location through this app. Its InfoPlist.strings translate the
# location prompt.
/bin/rm -rf "$location_app"
/bin/mkdir -p "$location_app/Contents/MacOS" "$location_app/Contents/Resources"
/bin/cp "$root/VPhoneExecutable/VPhoneVirtualization/Resources/VPhoneLocation.Info.plist" \
    "$location_app/Contents/Info.plist"
/bin/cp "$TARGET_BUILD_DIR/vphone-location" "$location_app/Contents/MacOS/vphone-location"
/usr/bin/xcrun xcstringstool compile \
    "$root/VPhoneExecutable/VPhoneVirtualization/Resources/InfoPlist.xcstrings" \
    --output-directory "$location_app/Contents/Resources"

# vphone-vm needs Swift's span back-deployment library on macOS 15. Xcode's
# generic bundle has no main executable. Use a private load name for the VM child.
compatibility_library="$(/usr/bin/xcrun swift-stdlib-tool --print \
    --scan-executable "$macos/vphone-vm" --platform macosx | \
    /usr/bin/grep '/libswiftCompatibilitySpan.dylib$')"
/bin/cp "$compatibility_library" "$macos/libswiftCompatibilitySpan.vphone.dylib"
/usr/bin/install_name_tool -change @rpath/libswiftCompatibilitySpan.dylib \
    @loader_path/libswiftCompatibilitySpan.vphone.dylib "$macos/vphone-vm"
/usr/bin/install_name_tool -change @rpath/libswiftCompatibilitySpan.dylib \
    @loader_path/libswiftCompatibilitySpan.vphone.dylib "$macos/vphone-hv"
/bin/rm -f "$frameworks/libswiftCompatibilitySpan.dylib"

/usr/bin/codesign --force --sign - "$frameworks/VPhonePatchKit.framework"
/usr/bin/codesign --force --sign - "$macos/vphone-cli"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneDaemon/Configuration/VPhoneDaemon.entitlements" "$guest/vphoned"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneDaemon/Configuration/VPhoneDaemon.entitlements" "$guest/vphoned-tvos"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneDaemon/Configuration/VPhoneDaemon.entitlements" "$guest/vphoned-visionos"
"$macos/vphone-cli" sign "$guest/vphoned-visionos" --apple-adhoc --merge \
    --entitlements "$root/VPhoneDaemon/Configuration/VPhoneVisionOS.entitlements"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneDaemon/Configuration/VPhoneDaemon.entitlements" "$guest/vphoned-watchos"
/usr/bin/codesign --force --sign - "$macos/vphone-escalator"
/usr/bin/codesign --force --sign - "$macos/libswiftCompatibilitySpan.vphone.dylib"
/usr/bin/codesign --force --sign - "$macos/libvphone-kmutil-shim.dylib"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneExecutable/VPhoneVirtualization/Resources/VPhoneVirtualization.entitlements" "$macos/vphone-vm"
/usr/bin/codesign --force --sign - --entitlements "$root/VPhoneHypervisor/entitlements.plist" "$macos/vphone-hv"
# locationd keeps the requirement a client first registered with and turns
# away a client with another one while that one still runs. An ad hoc
# signature's implicit requirement is its cdhash, so each build would be a
# new app: after an update the grant is lost, and two machines on different
# bundles cannot both read the Mac's location. Every build names the helper by
# identifier instead. That lends nothing new: the helper already hands the
# location to whatever starts it.
/usr/bin/codesign --force --sign - \
    --requirements '=designated => identifier "com.vphone.bundle.location"' "$location_app"
/usr/bin/codesign --force --sign - "$bundle"

"${0:a:h}/ValidateBundle.sh" "$bundle"
