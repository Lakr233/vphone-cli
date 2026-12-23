#!/bin/zsh
# Launchpad's texts and errors in every language of the catalogue.
#   TranslationTests.sh [language…]
set -euo pipefail

launchpad="${0:a:h:h}"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT
languages=("$@")
(( $# )) || languages=(en zh-Hans ja ko vi)

contents="$temporary/Translation.app/Contents"
/bin/mkdir -p "$contents/MacOS" "$contents/Resources" "$temporary/app" "$temporary/helper"
/bin/cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.vphone.launchpad.translation-tests</string>
<key>CFBundleExecutable</key><string>translation-tests</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
</dict></plist>
PLIST
/usr/bin/xcrun xcstringstool compile "$launchpad/VPhoneLaunchpad/Localizable.xcstrings" -o "$contents/Resources" >/dev/null
for part in app helper; do
    sources="$launchpad/VPhoneLaunchpad"
    [[ $part == helper ]] && sources="$launchpad/VPhoneLaunchpadHelper"
    /usr/bin/xcrun xcstringstool extract --modern-localizable-strings --all-potential-swift-keys \
        -o "$temporary/$part" "$sources"/**/*.swift >/dev/null 2>&1
done

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library \
    "$launchpad/VPhoneLaunchpad/HostSetup/VPhoneLaunchpadHelperMessages.swift" \
    "$launchpad/Tests/TranslationTests.swift" \
    -o "$contents/MacOS/translation-tests"
result=0
for language in $languages; do
    "$contents/MacOS/translation-tests" "$launchpad" "$temporary" "$language" -AppleLanguages "($language)" || result=1
done
exit $result
