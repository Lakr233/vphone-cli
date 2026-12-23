#!/bin/zsh
# Launchpad's texts and errors in every language of the catalogue.
#   TranslationTests.sh [language…]
set -euo pipefail

launchpad="${0:a:h:h}"
# Where vphone-cli says why a template is outdated.
templates="${launchpad:h}/VPhoneKit/VPhoneCoreKit/Bundle/VPhoneMachineTemplates.swift"
# The check of the machine windows, which reads Swift literals and catalogues.
windows="${launchpad:h}/VPhoneExecutable/VPhoneVirtualization/Tests"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT
languages=("$@")
(( $# )) || languages=(en zh-Hans ja ko vi)

contents="$temporary/Translation.app/Contents"
/bin/mkdir -p "$contents/MacOS" "$contents/Resources" "$temporary"/{app,helper,templates}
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
extract() {
    local part="$1"
    shift
    /usr/bin/xcrun xcstringstool extract --modern-localizable-strings --all-potential-swift-keys \
        -o "$temporary/$part" "$@" >/dev/null 2>&1
}
extract app "$launchpad"/VPhoneLaunchpad/**/*.swift
extract helper "$launchpad"/VPhoneLaunchpadHelper/**/*.swift
extract templates "$templates"

/usr/bin/xcrun swiftc -swift-version 6 -strict-concurrency=complete \
    -parse-as-library \
    "$launchpad/VPhoneLaunchpad/Command/VPhoneLaunchpadReceivedText.swift" \
    "$launchpad/Tests/TranslationTests.swift" \
    "$windows"/{MiddleDots,SourceTexts}.swift \
    -o "$contents/MacOS/translation-tests"
result=0
for language in $languages; do
    "$contents/MacOS/translation-tests" "$launchpad" "$temporary" "$templates" "$language" -AppleLanguages "($language)" || result=1
done
exit $result
