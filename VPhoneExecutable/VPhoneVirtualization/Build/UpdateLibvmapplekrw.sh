#!/bin/zsh
# vphone-tier: build
#
# Sync or verify VPhoneGuestComponents/libvmapplekrw against upstream libvmapplekrw.
#
#   UpdateLibvmapplekrw.sh
#       verify that VPhoneGuestComponents/libvmapplekrw matches the pinned commit
#   UpdateLibvmapplekrw.sh <revision>
#       sync VPhoneGuestComponents/libvmapplekrw to a commit, branch or tag of
#       https://github.com/owngoal-dev/libvmapplekrw.git and pin its commit below
#
# Nothing here runs during the VPhone build: the libvmapplekrw sources live in
# VPhoneGuestComponents/libvmapplekrw and compile via VPhoneGuestComponents/Makefile
# during StageBundle.sh. After syncing, run a VPhone bundle build, which checks
# the products (ValidateBundle.sh), and the tests of the kernels that link the
# kext (KernelCacheMixerTests).
set -euo pipefail

repository="https://github.com/owngoal-dev/libvmapplekrw.git"
pinned="aef1dcc941f2b7bfed9dba15fec16612be360da7"

root="$(cd "${0:a:h}/../../.." && pwd)"
destination="$root/VPhoneGuestComponents/libvmapplekrw"
revision="${1:-$pinned}"

work="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT

/usr/bin/git clone --quiet "$repository" "$work/libvmapplekrw"
# A branch is known here only by the name of its remote.
commit="$(/usr/bin/git -C "$work/libvmapplekrw" rev-parse --verify --quiet "$revision^{commit}" \
    || /usr/bin/git -C "$work/libvmapplekrw" rev-parse --verify --quiet "origin/$revision^{commit}")" || {
    print -u2 "$repository has no revision $revision."
    exit 1
}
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
    # A new file in place of this one: the shell still reads the old one.
    script="${0:a}"
    /usr/bin/sed "s/^pinned=\"[0-9a-f]*\"\$/pinned=\"$resolved\"/" "$script" > "$work/script"
    /usr/bin/grep -q "^pinned=\"$resolved\"\$" "$work/script" || {
        print -u2 "Could not pin $resolved in $script."
        exit 1
    }
    /bin/chmod 755 "$work/script"
    /bin/mv -f "$work/script" "$script"
    print "Synced $destination to $resolved and pinned it in ${script:t}."
fi
