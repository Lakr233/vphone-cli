#!/bin/zsh
# vphone-tier: build
set -euo pipefail

# Compiles the real VPhoneHypervisorBackend with a C session that only records
# its configuration. The types it takes from VPhoneCoreKit are in the test file.
root="$(cd "${0:a:h}/../../.." && pwd)"
source="$root/VPhoneExecutable/VPhoneVirtualization/UI/VirtualMachine/VPhoneHypervisorBackend.swift"
out="$root/.build/backend-boot-arguments-tests"
mkdir -p "$out"
grep -v '^import VPhoneCoreKit$' "$source" > "$out/VPhoneHypervisorBackend.swift"
{
    print '#include <stdlib.h>'
    grep -oE 'vphone_hv_[a-z_]+\(' "$source" | sort -u | grep -vE '_config_t|session_create' | sed 's/.*/void &void) { abort(); }/'
} > "$out/unused.c"
xcrun --sdk macosx clang -target arm64-apple-macos15.0 -c "$out/unused.c" -o "$out/unused.o"
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.0 \
    -module-cache-path "$out/module-cache" -I "$root/VPhoneHypervisor" \
    "$out/VPhoneHypervisorBackend.swift" "${0:a:h}/BackendBootArgumentsTests.swift" "$out/unused.o" \
    -o "$out/BackendBootArgumentsTests"
"$out/BackendBootArgumentsTests"
