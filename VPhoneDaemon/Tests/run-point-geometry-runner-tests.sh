#!/bin/zsh
set -euo pipefail

# Pass a checkout at the daemon's pin, e.g. .build/icli from CI.
(( $# == 1 )) || { print -u2 "usage: ${0:t} <pinned-icli-checkout>"; exit 2; }
repo="${0:a:h:h:h}"
checkout="${1:A}"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vphone-point-runner.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Exercise the real runner with a private HOME and build directory.
ln -s "$repo/VPhoneDaemon" "$tmp/VPhoneDaemon"
ln -s "$repo/VPhoneExecutable" "$tmp/VPhoneExecutable"
runner="$tmp/VPhoneDaemon/Tests/run-point-geometry-tests.sh"
export HOME="$tmp/home"
shared="$HOME/Library/Caches/vphone-cli/source-packages/checkouts/icli"
localCheckout="$tmp/.build/XcodeBundle/SourcePackages/checkouts/icli"
mkdir -p "${shared:h}" "${localCheckout:h}"
ln -s "$checkout" "$shared"
# A stale local checkout must not mask the shared pin.
ln -s "$repo" "$localCheckout"
zsh "$runner"

# An explicit revision mismatch must fail even when a matching cache exists.
if zsh "$runner" --icli "$localCheckout" >"$tmp/output" 2>&1; then
    print -u2 "accepted an explicit checkout at the wrong revision"
    exit 1
fi
grep -q 'does not match the consumer pin' "$tmp/output"
print "Point geometry checkout selection passed"
