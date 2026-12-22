#!/bin/zsh
# vphone-tier: build
set -euo pipefail
out="$(mktemp -d "${TMPDIR:-/tmp}/vphone-recording-timeline.XXXXXXXX")"
trap '/bin/rm -rf "$out"' EXIT
xcrun --sdk macosx swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
    -module-cache-path "$out/module-cache" \
    -target arm64-apple-macos15.0 \
    "${0:a:h:h}/UI/HostDevices/VPhoneRecordingTimeline.swift" \
    "${0:a:h}/RecordingTimelineTests.swift" -o "$out/test"
"$out/test" "$out/variable-interval.mov"
print 'Recording timeline: movie preserved the 320 ms capture gap and skipped sub-tick duplicates'
