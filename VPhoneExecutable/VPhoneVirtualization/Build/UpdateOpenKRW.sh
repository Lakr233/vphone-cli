#!/bin/zsh
# vphone-tier: build
#
# Sync or verify VPhoneGuestComponents/OpenKRW against upstream OpenKRW.
#
#   UpdateOpenKRW.sh            verify VPhoneGuestComponents/OpenKRW matches
#                               the pinned upstream commit
#   UpdateOpenKRW.sh <commit>   sync VPhoneGuestComponents/OpenKRW to <commit>
#                               from https://github.com/owngoal-dev/OpenKRW.git
#
# Nothing here runs during the VPhone build: the OpenKRW sources live in
# VPhoneGuestComponents/OpenKRW and compile via VPhoneGuestComponents/Makefile
# during StageBundle.sh. After syncing to a new commit, update `pinned` below
# and run a VPhone bundle build and ValidateBundle.sh.
set -euo pipefail

repository="https://github.com/owngoal-dev/OpenKRW.git"
pinned="5ead73cda5c8a889511bf718fff44c7c7d205153"

root="$(cd "${0:a:h}/../../.." && pwd)"
destination="$root/VPhoneGuestComponents/OpenKRW"
commit="${1:-$pinned}"

if [[ "$commit" == "PENDING_WAVE2_PIN" ]]; then
    print -u2 "OpenKRW commit is not pinned yet. Run: ${0:t} <commit-sha>"
    exit 1
fi

work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT

/usr/bin/git clone --quiet "$repository" "$work/OpenKRW"
/usr/bin/git -C "$work/OpenKRW" checkout --quiet --detach "$commit"
resolved="$(/usr/bin/git -C "$work/OpenKRW" rev-parse HEAD)"
print "commit  $resolved"

# Strip VCS metadata so the checked-in tree stays plain files (no submodule).
/bin/rm -rf "$work/OpenKRW/.git"

if (( $# == 0 )); then
    [[ -d "$destination" ]] || {
        print -u2 "Missing $destination; run ${0:t} $pinned to sync it."
        exit 1
    }
    /usr/bin/diff -ru "$work/OpenKRW" "$destination" || {
        print -u2 "VPhoneGuestComponents/OpenKRW differs from pinned commit $pinned."
        exit 1
    }
    print "VPhoneGuestComponents/OpenKRW matches $pinned"
else
    /bin/rm -rf "$destination"
    /bin/mkdir -p "$destination"
    /bin/cp -R "$work/OpenKRW/." "$destination/"
    print "Synced $destination to $resolved; update pinned in ${0:t}."
fi
