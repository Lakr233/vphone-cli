#!/bin/zsh
set -euo pipefail

# Builds the VPhone scheme in Debug for local tests and prints the bundle path:
#   scripts/build-bundle.zsh [<DerivedData folder>]   (default <repo>/.build/XcodeBundle)
# All worktrees share compiled objects and package checkouts in ~/Library/Caches/vphone-cli, so the first build in a
# new worktree is not a full one. Xcode trims the objects to 3 GB when a build starts. Two builds must not run at once:
# both would change the package checkouts. CI and the release workflow pass their own flags and cache.
# Do not copy the prefix mapping settings into a test run: they also change #filePath, and tests that read files of the
# repository through it fail. With the cache settings alone they pass.
# The build log goes to .build/build-bundle.log; on failure the last error lines are printed and the exit is 1.

root=${0:a:h:h}
mkdir -p "$root/.build"
log=$root/.build/build-bundle.log
derived=${1:-$root/.build/XcodeBundle}
# Prefix mappings compare text, so /tmp has to be written as /private/tmp.
derived=${derived:A}
cache=${HOME:?}/Library/Caches/vphone-cli
packages=$cache/source-packages
objects=$cache/compile-cache
mkdir -p "$packages" "$objects"
mappings="$packages=/^spm $derived=/^dd $root=/^wt"

cd "$root"
if ! xcodebuild -workspace VPhone.xcworkspace -scheme VPhone -configuration Debug \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
        -clonedSourcePackagesDirPath "$packages" -onlyUsePackageVersionsFromResolvedFile \
        COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$objects" COMPILATION_CACHE_LIMIT_SIZE=3G \
        SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
        CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
        SWIFT_OTHER_PREFIX_MAPPINGS="$mappings" CLANG_OTHER_PREFIX_MAPPINGS="$mappings" \
        COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
        VPHONE_CLONED_SOURCE_PACKAGES_PATH="$packages" build > "$log" 2>&1; then
  grep -E 'error:' "$log" | sort -u | head -20 >&2
  print -u2 "build failed; see $log"
  exit 1
fi
print -r -- "$derived/Build/Products/Debug/VPhone.bundle"
