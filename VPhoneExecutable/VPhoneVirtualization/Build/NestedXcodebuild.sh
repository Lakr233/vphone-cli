#!/bin/zsh
# vphone-tier: build
# Runs xcodebuild for a project another build phase depends on:
#   NestedXcodebuild.sh -project <p> -scheme <s> -derivedDataPath <d> ... build
# Every nested build goes through here, so all of them get the compilation
# cache, the shared package folder and the prefix mappings of the outer build.
#
# With `--products <folder>` first, a build is skipped when its last successful
# run had the same arguments, settings, toolchain and source files, and every
# file it left in that folder is still the one it wrote.
set -euo pipefail

script="${0:a}"
root="$(cd "${script:h}/../../.." && pwd)"

# Build prefix mapping list for a nested project so its shared SourcePackages
# (if any) maps to /^spm, its DerivedData maps to /^dd, the repo root maps to
# /^wt, and any extra caller mappings are kept.
nested_prefix_mappings() {
    local dd="$1"
    local outer="${2:-}"
    local -a mappings=()
    if [[ -n "${VPHONE_CLONED_SOURCE_PACKAGES_PATH:-}" ]]; then
        mappings+=("${VPHONE_CLONED_SOURCE_PACKAGES_PATH}=/^spm")
    fi
    if [[ -n "$dd" ]]; then
        mappings+=("${dd}=/^dd")
    fi
    mappings+=("${root}=/^wt")
    local tok
    for tok in ${=outer}; do
        if [[ "$tok" == *'=/^spm' || "$tok" == *'=/^dd' || "$tok" == "${root}=/^wt" ]]; then
            continue
        fi
        mappings+=("$tok")
    done
    print -r -- "${(j: :)mappings}"
}

products=""
if [[ "${1:-}" == "--products" ]]; then
    products="${2:?}"
    shift 2
fi

dd=""
i=1
while (( i <= $# )); do
    if [[ "${argv[i]}" == "-derivedDataPath" ]] && (( i < $# )); then
        dd="${argv[i+1]}"
        (( i += 2 ))
        continue
    fi
    (( ++i ))
done

extra_flags=()
if [[ -n "${VPHONE_CLONED_SOURCE_PACKAGES_PATH:-}" ]]; then
    extra_flags+=(-clonedSourcePackagesDirPath "$VPHONE_CLONED_SOURCE_PACKAGES_PATH" -onlyUsePackageVersionsFromResolvedFile)
fi
if [[ -n "${VPHONE_PACKAGE_CACHE_PATH:-}" ]]; then
    extra_flags+=(-packageCachePath "$VPHONE_PACKAGE_CACHE_PATH")
fi
if [[ -n "${VPHONE_XCODE_JOBS:-}" ]]; then
    extra_flags+=(-jobs "$VPHONE_XCODE_JOBS")
fi

# The VPHONE_* values are passed on as settings, because a script phase of the
# nested build sees its build settings but not this environment.
extra_settings=()
for setting in \
    COMPILATION_CACHE_ENABLE_CACHING \
    COMPILATION_CACHE_CAS_PATH \
    COMPILATION_CACHE_LIMIT_SIZE \
    COMPILATION_CACHE_LIMIT_PERCENT \
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS \
    SWIFT_ENABLE_PREFIX_MAPPING \
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING \
    CLANG_ENABLE_PREFIX_MAPPING \
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING \
    COMPILER_INDEX_STORE_ENABLE \
    INDEX_ENABLE_DATA_STORE \
    GCC_GENERATE_DEBUGGING_SYMBOLS \
    VPHONE_CLONED_SOURCE_PACKAGES_PATH \
    VPHONE_PACKAGE_CACHE_PATH \
    VPHONE_XCODE_JOBS
do
    value="${(P)setting:-}"
    if [[ -n "$value" ]]; then
        extra_settings+=("${setting}=${value}")
    fi
done

if [[ "${SWIFT_ENABLE_PREFIX_MAPPING:-}" == "YES" ]]; then
    extra_settings+=("SWIFT_OTHER_PREFIX_MAPPINGS=$(nested_prefix_mappings "$dd" "${SWIFT_OTHER_PREFIX_MAPPINGS:-}")")
fi
if [[ "${CLANG_ENABLE_PREFIX_MAPPING:-}" == "YES" ]]; then
    extra_settings+=("CLANG_OTHER_PREFIX_MAPPINGS=$(nested_prefix_mappings "$dd" "${CLANG_OTHER_PREFIX_MAPPINGS:-}")")
fi

# Every folder a nested project compiles from. vphoned includes headers of
# VPhoneGuestComponents.
nested_sources=(VPhoneKit VPhoneDaemon VPhoneGuestComponents VPhoneExecutable/VPhoneCommand)

inputs_digest() {
    local developer="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p)}"
    {
        print -rl -- "$root" "${extra_flags[@]}" "$@" "${extra_settings[@]}"
        # The compilers and SDKs are identified by the versions of this Xcode.
        /sbin/sha256sum "$script" "${developer:h}/version.plist" \
            "$developer/Platforms/"{MacOSX,iPhoneOS,AppleTVOS}.platform/version.plist
        cd "$root"
        /usr/bin/find "${nested_sources[@]}" -type f ! -path '*/xcuserdata/*' ! -name .DS_Store -print0 |
            LC_ALL=C /usr/bin/sort -z | /usr/bin/xargs -0 /sbin/sha256sum
        /usr/bin/find "${nested_sources[@]}" -type l -exec /usr/bin/stat -f '%N %Y' {} + | LC_ALL=C /usr/bin/sort
    } | /sbin/sha256sum
}

# Size and modification time of each product; any other build that touched one
# changes this.
list_products() {
    [[ -d "$products" ]] || return 0
    /usr/bin/find "$products" \( -type f -o -type l \) -exec /usr/bin/stat -f '%z %Fm %N' {} + | LC_ALL=C /usr/bin/sort
}

stamp=""
if [[ -n "$products" && -n "$dd" ]]; then
    name="$(print -rl -- "$products" "$@" | /sbin/sha256sum)"
    stamp="$dd/nested-build-${name[1,16]}"
    digest="$(inputs_digest "$@")"
    if [[ -s "$stamp.products" && -s "$stamp.inputs" && "$(<"$stamp.inputs")" == "$digest" ]] &&
        [[ -z "$(LC_ALL=C /usr/bin/comm -23 "$stamp.products" <(list_products))" ]]; then
        print -r -- "Nothing changed since the last build, skipped: xcodebuild $*"
        exit 0
    fi
    /bin/rm -f "$stamp.inputs" "$stamp.products"
fi

# Xcode exports the outer target's SDK and package paths to build phases. Start
# from an empty environment so each project resolves its own graph.
/usr/bin/env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    ${DEVELOPER_DIR:+"DEVELOPER_DIR=$DEVELOPER_DIR"} \
    ${SWIFTPM_NETRC_DATA:+"SWIFTPM_NETRC_DATA=$SWIFTPM_NETRC_DATA"} \
    ${SWIFTPM_MIRROR_CONFIG:+"SWIFTPM_MIRROR_CONFIG=$SWIFTPM_MIRROR_CONFIG"} \
    /usr/bin/xcodebuild -hideShellScriptEnvironment "${extra_flags[@]}" "$@" "${extra_settings[@]}"

# A source file edited during the build makes the digest differ; then the next
# run builds again.
if [[ -n "$stamp" && "$(inputs_digest "$@")" == "$digest" ]]; then
    list_products > "$stamp.products"
    print -r -- "$digest" > "$stamp.inputs"
fi
