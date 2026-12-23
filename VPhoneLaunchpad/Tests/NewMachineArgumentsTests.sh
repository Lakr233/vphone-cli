#!/bin/zsh
# vphone-tier: build
# NewMachineArgumentsTests.sh [--record]: sets New Machine up through its
# controls, for every family and every advanced option, presses Create and
# compares every call of `vphone-cli` and of the helper with
# NewMachineArguments/Expected.txt. That file was recorded with
# the sources of the tag 3.3.1: this script, build-app.zsh, NewMachineArguments
# and FormHeight/FormHeightTerminal.swift copied into a checkout of it, and run
# there with --record. That tag's preview is brought up to this one first: the
# releases and the patch sets of the presets in VPhoneLaunchpadPreview.swift,
# which are the test's data. For a change that is meant, --record writes it again.
#
# Nothing real runs: `vphone-cli` and the helper are stand-ins that note what
# they are asked for, and the store of Core Bundles is a folder of the test.
# The windows stay off the screen.
set -euo pipefail
source "${0:a:h}/build-app.zsh"
expected="$tests/NewMachineArguments/Expected.txt"
# Short, as a machine's path has a limit.
work="$(mktemp -d /private/tmp/nm.XXXXXX)"
trap 'rm -rf -- "${work:?}"' EXIT

# The store's place is a constant, as it is root's; here it comes from outside.
# And no version is checked on this Mac before it runs.
replace() {
    local source="$1" what="$2" with="$3" copy="$repo/.build/new-machine-arguments-tests/replaced/${1:t}"
    mkdir -p "${copy:h}"
    WHAT="$what" WITH="$with" perl -0pe 's/\Q$ENV{WHAT}\E/$ENV{WITH}/ or die "nothing to replace\n"' "$launchpad/$source" > "$copy.new"
    cmp -s "$copy.new" "$copy" || mv "$copy.new" "$copy"
    leftOut+=("${copy:t:r}")
    replaced+=("$copy")
}
replaced=()
replace VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift \
    '"/Library/Application Support/vphone-launchpad/Bundles"' \
    'ProcessInfo.processInfo.environment["NEW_MACHINE_WORK"]! + "/store"'
replace VPhoneLaunchpad/CoreBundle/VPhoneLaunchpadCoreBundle.swift \
    'private var checkedThisSession: Set<String> = []' \
    'private var checkedThisSession: Set<String> { get { Set(VPhoneLaunchpadPreview.releases.map(\.version)) } set {} }'
leftOut+=(VPhoneLaunchpadHelperClient)
build_app new-machine-arguments-tests $replaced "$tests"/NewMachineArguments/*.swift "$tests/FormHeight/FormHeightTerminal.swift"

failed=0
NEW_MACHINE_WORK="$work" NEW_MACHINE_CLI="$tests/NewMachineArguments/vphone-cli.sh" \
    run_app new-machine-arguments-tests -AppleLanguages "(en)" || failed=1
if [[ ${1:-} == --record ]]; then
    (( failed )) && exit 1
    cp "$work/calls.txt" "$expected"
    print "recorded $(grep -c '^== ' "$expected") machines"
    exit 0
fi
diff -u "$expected" "$work/calls.txt" || { print -u2 "New Machine asks for something else than before"; failed=1; }
(( failed )) && exit 1
print "$(grep -c '^== ' "$expected") machines, the same calls as before"
