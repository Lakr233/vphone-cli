#!/bin/zsh
set -euo pipefail

tests=${0:a:h}
ui="$tests/../UI"
server="$ui/VPhoneHostAutomationServer.swift"
recorder="$ui/HostDevices/VPhoneScreenRecorder.swift"
out="$tests/../../../.build/screenshot-tests"
mkdir -p "$out"

# Compile the production screenshot, geometry and touch handlers against the
# fixture display and guest control with the same Swift 6 concurrency checks.
{
    cat "$tests/AutomationScreenshotFixture.swiftfrag"
    awk '/^    func saveScreenshot\(/ { copying=1 } copying; copying && /^    }$/ { copying=0 }' "$recorder"
    print '}'
    print 'extension FixtureServer {'
    awk '/^    private (struct (DisplaySource|JPEGScreenCapture)|enum LosslessCaptureOutcome|func (automationInputGeometry|tap|swipe|normalizedPoint|screenshotReply|screenDescriptor|standardDisplaySource|displayModeBounds|losslessScreenshot|automationScreenshotCapture|compactJPEG)\()|^    private nonisolated static func reply\(/ { copying=1 } copying; copying && /^    }$/ { copying=0 }' "$server"
    print '}'
    print 'extension FixtureServer {'
    print '    func handle(_ json: [String: Any]) async -> Data {'
    print '        do {'
    print '            switch json["t"] as? String {'
    awk '/^            case / { copying = ($0 ~ /^            case "(screenshot|display\.geometry|tap|swipe)":$/) } copying' "$server"
    print '            default: return Self.reply(ok: false, error: "unsupported command")'
    print '            }'
    print '            return Self.reply(ok: true)'
    print '        } catch {'
    print -r '            return Self.reply(ok: false, error: "\(error)")'
    print '        }'
    print '    }'
    print '}'
    cat "$tests/AutomationScreenshotTests.swift"
} > "$out/Fixture.swift"

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    -module-cache-path "$out/modules" \
    "$tests/../../../VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneDisplayOrientation.swift" \
    "$out/Fixture.swift" -o "$out/screenshot-tests"
"$out/screenshot-tests"
