#!/bin/zsh
# vphone-tier: build
set -euo pipefail

destination=${2:-}
if [[ ${1:-} == --check ]]; then
    if (( $# < 2 || $# > 3 )) || [[ $# == 3 && ${3:-} != --require-notices ]]; then
        print -u2 'usage: stage-package-notices.zsh --check destination [--require-notices]'
        exit 1
    fi
    require_notices=0
    [[ ${3:-} != --require-notices ]] || require_notices=1
    missing_notices=0
    [[ -s "$destination/manifest.tsv" ]] || { print -u2 'Missing package notice manifest'; exit 1; }
    # Pinned binary packages whose artifacts carry no notices yet, each with
    # the publisher change that adds them (package-notice-exceptions.tsv).
    exceptions=${VPHONE_NOTICE_EXCEPTIONS:-${0:a:h}/package-notice-exceptions.tsv}
    typeset -A excepted
    if [[ -f $exceptions ]]; then
        while IFS=$'\t' read -r identity revision tracked; do
            [[ -n $identity && $identity != \#* ]] || continue
            excepted[$identity@$revision]=$tracked
        done < "$exceptions"
    fi
    while IFS=$'\t' read -r identity revision kind relative digest; do
        if [[ $kind == artifact_missing && -n ${excepted[$identity@$revision]:-} ]]; then
            print -u2 "No artifact notice file supplied by $identity at $revision; admitted until ${excepted[$identity@$revision]}"
            continue
        fi
        if [[ $kind == (missing|artifact_missing) ]]; then
            print -u2 "No $kind notice file supplied by $identity at $revision"
            missing_notices=1
            continue
        fi
        file="$destination/$identity/$revision/$kind/$relative"
        sha_out=$([[ -s $file ]] && /usr/bin/shasum -a 256 -- "$file" || true)
        [[ -n $sha_out && ${sha_out%% *} == "$digest" ]] || {
            print -u2 "Missing or changed package notice: $identity/$relative"
            exit 1
        }
    done < "$destination/manifest.tsv"
    if (( require_notices && missing_notices )); then
        print -u2 'Cannot distribute packages with missing notices'
        exit 1
    fi
    exit 0
fi

destination=${1:?usage: stage-package-notices.zsh destination resolved source-packages [resolved source-packages ...]}
shift
(( $# > 0 && $# % 2 == 0 )) || { print -u2 'Expected resolved/source-packages pairs'; exit 1; }
[[ ${destination:A} != / ]] || { print -u2 'The notice destination cannot be the filesystem root'; exit 1; }
/bin/rm -rf -- "${destination:?}"
/bin/mkdir -p "$destination"
manifest="$destination/manifest.tsv"
: > "$manifest"

# Avoid macOS /bin/zsh 5.9 async process-substitution (`done < <(...)`) hangs in
# `zwaitjob` by staging command output in explicit temp files under a trapped dir.
tmp_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/stage-package-notices.XXXXXX")
trap '[[ -n ${tmp_dir:-} && -d $tmp_dir ]] && /bin/rm -rf -- "${tmp_dir:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
tree_list="$tmp_dir/ls-tree.nul"
artifact_list="$tmp_dir/artifacts.nul"

is_notice() {
    local relative=${1:l}
    [[ ${relative:t} == (license*|licence*|copying*|notice*|*third*party*notice*)
        || /$relative == */(licenses|licences|notices)/* ]]
}

record_notice_file() {
    local identity=$1 revision=$2 kind=$3 relative=$4 target=$5
    [[ -s $target ]] || { /bin/rm -f -- "$target"; return 0; }
    /bin/chmod 0644 "$target"
    local sha_out digest
    sha_out=$(/usr/bin/shasum -a 256 -- "$target")
    digest=${sha_out%% *}
    printf '%s\t%s\t%s\t%s\t%s\n' "$identity" "$revision" "$kind" "$relative" "$digest" >> "$manifest"
}

package_directory() {
    local parent=$1 identity=$2 candidate
    for candidate in "$parent"/*(N/); do
        [[ ${candidate:t:l} == "$identity" ]] && { print -r -- "$candidate"; return; }
    done
    return 1
}

typeset -A seen_packages
typeset -A seen_checkouts

while (( $# )); do
    resolved=$1
    packages=$2
    shift 2
    count=$(/usr/bin/plutil -extract pins raw -o - "$resolved")
    for (( i = 0; i < count; i++ )); do
        identity=$(/usr/bin/plutil -extract pins.$i.identity raw -o - "$resolved")
        revision=$(/usr/bin/plutil -extract pins.$i.state.revision raw -o - "$resolved")
        checkout=$(package_directory "$packages/checkouts" "$identity") || {
            print -u2 "Missing package checkout: $identity"
            exit 1
        }
        pkg_key="${identity}"$'\x1f'"${revision}"$'\x1f'"${packages:A}"
        [[ -z ${seen_packages[$pkg_key]:-} ]] || continue
        seen_packages[$pkg_key]=1

        [[ $(/usr/bin/git -C "$checkout" rev-parse HEAD) == "$revision" ]] || {
            print -u2 "Package checkout does not match its pin: $identity"
            exit 1
        }
        checkout_key="${identity}"$'\x1f'"${revision}"
        if [[ -n ${seen_checkouts[$checkout_key]:-} ]]; then
            found=${seen_checkouts[$checkout_key]}
        else
            found=0
            # Read committed blobs, preserving exact pinned bytes and nested paths.
            /usr/bin/git -C "$checkout" ls-tree -r -z "$revision" > "$tree_list"
            while IFS= read -r -d '' entry; do
                metadata=${entry%%$'\t'*}
                relative=${entry#*$'\t'}
                [[ $metadata == 100???\ blob\ * ]] || continue
                is_notice "$relative" || continue
                target="$destination/$identity/$revision/checkout/$relative"
                /bin/mkdir -p "${target:h}"
                /usr/bin/git -C "$checkout" cat-file blob "$revision:$relative" > "$target"
                record_notice_file "$identity" "$revision" checkout "$relative" "$target"
                found=1
            done < "$tree_list"
            seen_checkouts[$checkout_key]=$found
        fi
        # Only notice files from this package's downloaded binary targets.
        # SDKs, build products and firmware directories are never traversed.
        artifact=$(package_directory "$packages/artifacts" "$identity") || artifact=''
        if [[ -d $artifact ]]; then
            artifact_found=0
            /usr/bin/find "$artifact" -type f -print0 > "$artifact_list"
            while IFS= read -r -d '' file; do
                relative=${file#$artifact/}
                is_notice "$relative" || continue
                target="$destination/$identity/$revision/artifacts-${packages:h:t}/$relative"
                /bin/mkdir -p "${target:h}"
                /bin/cp -f -- "$file" "$target"
                record_notice_file "$identity" "$revision" "artifacts-${packages:h:t}" "$relative" "$target"
                found=1
                artifact_found=1
            done < "$artifact_list"
            if (( ! artifact_found )); then
                printf '%s\t%s\tartifact_missing\t-\t-\n' "$identity" "$revision" >> "$manifest"
            fi
        fi
        if (( ! found )); then
            printf '%s\t%s\tmissing\t-\t-\n' "$identity" "$revision" >> "$manifest"
        fi
    done
done
LC_ALL=C /usr/bin/sort -u "$manifest" -o "$manifest"
# In-place sort on macOS can replace the manifest with a mode-0600 file.
/bin/chmod 0644 "$manifest"
"$0" --check "$destination"
