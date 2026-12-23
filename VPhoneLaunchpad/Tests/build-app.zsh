# Sourced by the tests that open the forms of Launchpad.
#   build_app <name> <Swift files>...
# builds the app's own sources with these in place of its delegate and its
# terminal, into .build/<name>, and sets app to the Contents of the result.
# leftOut names more files of the app that the test replaces. run_app <name>
# <argument>... runs it with a home of its own, so that no setting or machine
# of the user is read.
tests="${${(%):-%x}:a:h}"
repo="${tests:h:h}"
launchpad="$repo/VPhoneLaunchpad"
source "$repo/VPhoneExecutable/VPhoneVirtualization/Tests/build-interface-module.zsh"
leftOut=()

build_app() {
    local name="$1" out="$repo/.build/$1" core="$repo/.build/launchpad-core"
    shift
    app="$out/$name.app/Contents"
    mkdir -p "$out/objects" "$core" "$app/MacOS" "$app/Resources"

    # VPhoneCoreKit without the file that needs ArgumentParser, but for the one
    # type in it the rest of the kit uses.
    local boot="$repo/VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneBootCommand.swift"
    local planner="$core/BootPlanner.swift"
    { print "import Foundation"; sed -n '/^public enum VPhoneHypervisorBootPlanner/,/^}/p' "$boot"; } > "$planner.new"
    cmp -s "$planner.new" "$planner" || mv "$planner.new" "$planner"
    local kit=("$repo"/VPhoneKit/VPhoneCoreKit/**/*.swift)
    kit=(${kit:#$boot} "$planner")
    if [[ ! -f "$core/libVPhoneCoreKit.a" || -n "$(find $kit -newer "$core/libVPhoneCoreKit.a")" ]]; then
        xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.0 \
            -module-cache-path "$core/module-cache" -emit-module -emit-library -static -module-name VPhoneCoreKit \
            -emit-module-path "$core/VPhoneCoreKit.swiftmodule" -o "$core/libVPhoneCoreKit.a" $kit
    fi

    local file sources=() replaced=(VPhoneLaunchpadAppDelegate VPhoneLaunchpadTerminal $leftOut)
    for file in "$launchpad"/VPhoneLaunchpad/**/*.swift "$launchpad"/VPhoneLaunchpadShared/**/*.swift; do
        (( ${replaced[(Ie)${file:t:r}]} )) || sources+=("$file")
    done
    sources+=("$@")
    {
        print "{ \"\": {\"swift-dependencies\": \"$out/objects/module.swiftdeps\"}"
        for file in $sources; do
            print ", \"$file\": {\"object\": \"$out/objects/${file:t:r}.o\", \"swift-dependencies\": \"$out/objects/${file:t:r}.swiftdeps\"}"
        done
        print "}"
    } > "$out/files.json"
    xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -default-isolation MainActor -D DEBUG \
        -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature NonisolatedNonsendingByDefault \
        -target arm64-apple-macos15.0 -module-cache-path "$core/module-cache" -module-name VPhoneLaunchpad \
        -incremental -output-file-map "$out/files.json" -j 4 \
        -I "$interfacekit" -I "$core" -L "$interfacekit" -L "$core" -lVPhoneInterfaceKit -lVPhoneCoreKit \
        $sources -o "$app/MacOS/$name"
    xcrun xcstringstool compile "$launchpad/VPhoneLaunchpad/Localizable.xcstrings" -o "$app/Resources" >/dev/null
    local version="$(sed -n 's/^MARKETING_VERSION *= *//p' "$launchpad/Configuration/Version.xcconfig")"
    cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.vphone.launchpad.$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleShortVersionString</key><string>$version</string>
</dict></plist>
PLIST
    codesign --force --sign - "${app:h}" 2>/dev/null
}

run_app() {
    local name="$1" home result=0
    shift
    home="$(mktemp -d)"
    mkdir -p "$home/Library"
    HOME="$home" CFFIXED_USER_HOME="$home" "$app/MacOS/$name" "$@" -NSAppSleepDisabled YES || result=1
    rm -rf -- "${home:?}"
    return $result
}
