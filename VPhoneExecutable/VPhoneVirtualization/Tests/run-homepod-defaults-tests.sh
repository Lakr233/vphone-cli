#!/bin/zsh
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h:h}"
source "$tests/build-interface-module.zsh"
ui="$tests:h/UI/UserInterface"
out="$repo/.build/homepod-defaults-tests"
mkdir -p "$out"
xcrun --sdk macosx swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
    -target arm64-apple-macos15.0 -module-cache-path "$out/module-cache" \
    -I "$interfacekit" -L "$interfacekit" -lVPhoneInterfaceKit \
    "$ui/VPhoneLocalization.swift" \
    "$ui/Panels/Controls/VPhoneControlsFormRow.swift" \
    "$ui/Panels/Controls/VPhoneControlsMultilineField.swift" \
    "$ui/Panels/Controls/VPhoneHomePodDefaultsModel.swift" \
    "$ui/Panels/Controls/VPhoneHomePodDefaultsController.swift" \
    "$ui/Panels/Controls/VPhoneHomePodDebugModel.swift" \
    "$tests/HomePodDefaultsTests.swift" -o "$out/HomePodDefaultsTests"
"$out/HomePodDefaultsTests" "$@"
