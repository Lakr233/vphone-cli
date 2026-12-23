#!/bin/zsh
# vphone-tier: build
# FormHeightTests.sh [language...]: takes every form of Launchpad through its
# states and fails when the height of its content changes. The default is every
# language of the catalogue, as the length of a text decides where it wraps.
# FORM_PICTURES=<folder> also draws each state, FORM_ONLY=<part of a name>
# runs one form. The windows stay off the screen.
set -euo pipefail
source "${0:a:h}/build-app.zsh"
build_app form-height-tests "$tests"/FormHeight/*.swift

languages=("$@")
(( $# )) || languages=(en zh-Hans ja ko vi)
result=0
for language in $languages; do
    print -n "$language: "
    [[ -z ${FORM_PICTURES:-} ]] || mkdir -p "$FORM_PICTURES"
    run_app form-height-tests -AppleLanguages "($language)" || result=1
done
exit $result
