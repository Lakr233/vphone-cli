# Sourced by the test runners whose code under test imports VPhoneInterfaceKit.
# Builds the kit's sources into a static module, again only when one of them is
# newer than the library, and sets interfacekit: the directory to pass to -I
# and -L.
interfacekit="$(cd "${0:a:h}/../../.." && pwd)/.build/interfacekit-tests"
() {
    local sources=("${interfacekit:h:h}/VPhoneKit/VPhoneInterfaceKit"/**/*.swift)
    local library="$interfacekit/libVPhoneInterfaceKit.a" source stale=0
    [[ -f $library ]] || stale=1
    for source in $sources; do [[ $source -nt $library ]] && stale=1; done
    (( stale )) || return 0
    mkdir -p "$interfacekit"
    xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
        -target arm64-apple-macos15.0 -module-cache-path "$interfacekit/module-cache" \
        -emit-module -emit-library -static -module-name VPhoneInterfaceKit \
        -emit-module-path "$interfacekit/VPhoneInterfaceKit.swiftmodule" -o "$library" \
        $sources
}
