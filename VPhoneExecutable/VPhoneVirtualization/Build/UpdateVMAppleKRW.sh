#!/bin/zsh
# vphone-tier: build
#
# Sync or verify VPhoneGuestComponents/libvmapplekrw against upstream libvmapplekrw.
#
#   Updatelibvmapplekrw.sh            verify VPhoneGuestComponents/libvmapplekrw matches
#                               the pinned upstream commit
#   Updatelibvmapplekrw.sh <commit>   sync VPhoneGuestComponents/libvmapplekrw to <commit>
#                               from https://github.com/owngoal-dev/libvmapplekrw.git
#
# Nothing here runs during the VPhone build: the libvmapplekrw sources live in
# VPhoneGuestComponents/libvmapplekrw and compile via VPhoneGuestComponents/Makefile
# during StageBundle.sh. After syncing to a new commit, update `pinned` below
# and run a VPhone bundle build and ValidateBundle.sh.
set -euo pipefail

repository="https://github.com/owngoal-dev/libvmapplekrw.git"
pinned="39c42d24d93d0674122a6f21c699b04fcd1265a0"

root="$(cd "${0:a:h}/../../.." && pwd)"
destination="$root/VPhoneGuestComponents/libvmapplekrw"
commit="${1:-$pinned}"

if [[ "$commit" == "PENDING_WAVE2_PIN" ]]; then
    print -u2 "libvmapplekrw commit is not pinned yet. Run: ${0:t} <commit-sha>"
    exit 1
fi

work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT

/usr/bin/git clone --quiet "$repository" "$work/libvmapplekrw"
/usr/bin/git -C "$work/libvmapplekrw" checkout --quiet --detach "$commit"
resolved="$(/usr/bin/git -C "$work/libvmapplekrw" rev-parse HEAD)"
print "commit  $resolved"

# Strip VCS metadata so the checked-in tree stays plain files (no submodule).
/bin/rm -rf "$work/libvmapplekrw/.git"

if (( $# == 0 )); then
    [[ -d "$destination" ]] || {
        print -u2 "Missing $destination; run ${0:t} $pinned to sync it."
        exit 1
    }
    /usr/bin/diff -ru "$work/libvmapplekrw" "$destination" || {
        print -u2 "VPhoneGuestComponents/libvmapplekrw differs from pinned commit $pinned."
        exit 1
    }
    print "VPhoneGuestComponents/libvmapplekrw matches $pinned"
else
    /bin/rm -rf "$destination"
    /bin/mkdir -p "$destination"
    /bin/cp -R "$work/libvmapplekrw/." "$destination/"
    print "Synced $destination to $resolved; update pinned in ${0:t}."
fi
