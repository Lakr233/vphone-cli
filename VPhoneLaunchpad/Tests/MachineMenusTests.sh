#!/bin/zsh
# vphone-tier: build
# MachineMenusTests.sh: the menus of a machine in every state, of several, and
# the menu bar's. Fails when one is long, has a row that only informs, or lost
# an action or a shortcut.
set -euo pipefail
source "${0:a:h}/build-app.zsh"
build_app machine-menus-tests "$tests/MachineMenusTests.swift" "$tests/FormHeight/FormHeightTerminal.swift"
run_app machine-menus-tests -AppleLanguages "(en)"
