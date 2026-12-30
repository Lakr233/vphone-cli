#!/bin/zsh
# vphone-tier: build
#
# Sync or verify VPhoneGuestComponents/libvmapplephyrw against upstream libvmapplephyrw.
#
#   UpdateLibvmapplephyrw.sh            verify VPhoneGuestComponents/libvmapplephyrw matches
#                                       the pinned upstream commit
#   UpdateLibvmapplephyrw.sh <commit>   sync VPhoneGuestComponents/libvmapplephyrw to <commit>
#                                       from https://github.com/owngoal-dev/libvmapplephyrw.git
#
# libvmapplephyrw is built on demand via `make -C VPhoneGuestComponents libvmapplephyrw`
# and tested via `make -C VPhoneGuestComponents test-libvmapplephyrw`. It is intentionally
# not staged into VPhone.bundle or written into guest system disks.
set -euo pipefail

repository="https://github.com/owngoal-dev/libvmapplephyrw.git"
pinned="d9c7b5e64d450dbbb7d1046123a76ebea61bf630"

root="$(cd "${0:a:h}/../../.." && pwd)"
destination="$root/VPhoneGuestComponents/libvmapplephyrw"
commit="${1:-$pinned}"

work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT

/usr/bin/git clone --quiet "$repository" "$work/libvmapplephyrw"
/usr/bin/git -C "$work/libvmapplephyrw" checkout --quiet --detach "$commit"
resolved="$(/usr/bin/git -C "$work/libvmapplephyrw" rev-parse HEAD)"
print "commit  $resolved"

# Strip VCS metadata so the checked-in tree stays plain files (no submodule).
/bin/rm -rf "$work/libvmapplephyrw/.git"

if (( $# == 0 )); then
    [[ -d "$destination" ]] || {
        print -u2 "Missing $destination; run ${0:t} $pinned to sync it."
        exit 1
    }
    /usr/bin/diff -ru "$work/libvmapplephyrw" "$destination" || {
        print -u2 "VPhoneGuestComponents/libvmapplephyrw differs from pinned commit $pinned."
        exit 1
    }
    print "VPhoneGuestComponents/libvmapplephyrw matches $pinned"
else
    /bin/rm -rf "$destination"
    /bin/mkdir -p "$destination"
    /bin/cp -R "$work/libvmapplephyrw/." "$destination/"
    print "Synced $destination to $resolved; update pinned in ${0:t}."
fi
