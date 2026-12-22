#!/bin/zsh
# vphone-tier: build
# Checks the window's fold positions against the guest's own hinge limits.
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-fold-position.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

{
    print 'import Foundation'
    print 'enum VPhoneLocalization { static let bundle = Bundle.main }'
    /usr/bin/awk '/^enum VPhoneFoldPosition:/ { copying=1 } copying; copying && /^}$/ { exit }' \
        "$tests:h/UI/UserInterface/Panels/Fold/VPhoneFoldModel.swift"
} > "$temporary/FoldPosition.swift"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    -module-cache-path "$temporary/ModuleCache" \
    -import-objc-header "$repo/VPhoneGuestComponents/Hinge/VPhoneHingeState.h" \
    "$tests/FoldPositionTests.swift" "$temporary/FoldPosition.swift" -o "$temporary/FoldPositionTests"
"$temporary/FoldPositionTests"
