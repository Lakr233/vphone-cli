#!/bin/zsh
set -euo pipefail

: "${1:?usage: run-detach-stop-hint-tests.zsh <vphone-cli>}"
cli=${1:a}
work=$(mktemp -d)
work=${work:A}
trap 'rm -rf "$work"' EXIT
export CFFIXED_USER_HOME="$work/home" VPHONE_LIBRARY_ROOT="$work/default"
mkdir -p "$CFFIXED_USER_HOME" "$work/bin"
cd "$work"
for framework in "${cli:h}/VPhonePatchKit.framework" "${cli:h:h}/Frameworks/VPhonePatchKit.framework"; do
    if [[ -d "$framework" ]]; then
        ln -s "$framework" "$work/bin/VPhonePatchKit.framework"
        break
    fi
done
export TEST_CLI="$work/bin/vphone-cli" TEST_CHILD="$work/child" TEST_REAL_CLI="$work/bin/real-cli"
cp "$cli" "$TEST_REAL_CLI"

# The real CLI pauses at the picker. Before it re-executes itself, substitute
# the detached child in this temporary copy. No vphone-hv exists beside it.
cat > "$work/pick.exp" <<'TCL'
set timeout 15
spawn -noecho $env(TEST_CLI) vm launch --detach --timeout 1 {*}$argv
expect {
    "Enter number or name:" {}
    timeout { exit 2 }
    eof { exit 2 }
}
file rename -force -- $env(TEST_CHILD) $env(TEST_CLI)
send -- "1\r"
expect {
    eof {}
    timeout { exit 2 }
}
exit [lindex [wait] 3]
TCL

check_hint() {
    local name=$1 library=$VPHONE_LIBRARY_ROOT rc=0 hint log
    shift
    (( $# == 0 )) || library=${2:A}
    mkdir -p "$library/$name"
    "$cli" vm write-manifest --vm-dir "$library/$name" > /dev/null
    # An unreadable template record refuses the real child before VM preflight.
    # The fixture keeps its inherited descriptor open through the second launch.
    export TEST_HOLD="$library/$name/hold"
    touch "$library/$name/Template.plist" "$TEST_HOLD"
    # First re-exec the real CLI directly, with FD 3 free in one case and
    # occupied in the other. Both children must reach template validation.
    (
        if (( $# == 0 )); then exec 3<&-; else exec 3</dev/null; fi
        exec "$TEST_REAL_CLI" vm launch --detach --timeout 10 "$@" -- "$name"
    ) > "$work/handoff" 2>&1 || rc=$?
    if [[ $rc != 1 ]] || ! grep -qF "This is machine template $name" "$work/handoff"; then
        cat "$work/handoff" >&2
        return 1
    fi
    ln -f "$TEST_REAL_CLI" "$TEST_CLI"
    cat > "$TEST_CHILD" <<'SH'
#!/bin/sh
"$TEST_REAL_CLI" "$@"
touch "$TEST_HOLD.ready"
while [ -f "$TEST_HOLD" ]; do sleep 0.1; done
SH
    chmod +x "$TEST_CHILD"
    rc=0
    /usr/bin/expect -f "$work/pick.exp" -- "$@" > "$work/output" || rc=$?
    tr -d '\r' < "$work/output" > "$work/lines"
    if [[ $rc != 1 ]] || ! grep -qF 'vphoned did not answer within 1s' "$work/lines"; then
        cat "$work/lines" >&2
        return 1
    fi
    log=$(sed -n 's/^log //p' "$work/lines")
    for _ in {1..100}; do [[ -e "$TEST_HOLD.ready" ]] && break; sleep 0.1; done
    grep -qF "This is machine template $name" "$log" || { cat "$log" >&2; return 1; }
    cp "$log" "$work/before"
    rc=0
    "$TEST_REAL_CLI" vm launch --detach --timeout 1 "$@" -- "$name" > "$work/second" 2>&1 || rc=$?
    if [[ $rc != 1 ]] || ! grep -qF "VM '$name' is running or starting" "$work/second"; then
        cat "$work/second" >&2
        return 1
    fi
    cmp "$work/before" "$log"
    rm "$TEST_HOLD"
    hint=$(sed -n 's/^stop it with `\(.*\)`$/\1/p' "$work/lines")
    [[ "$hint" == 'vphone-cli vm stop '* ]]
    # Paste the hint from another directory. Only this temporary library has
    # the chosen name. Its empty machine has no disk or running VM to stop.
    ln -f "$TEST_REAL_CLI" "$TEST_CLI"
    local stopped
    stopped=$(cd / && PATH="$work/bin:$PATH" /bin/zsh -fc "$hint" </dev/null)
    [[ "$stopped" == "$name: not running" ]] || { print -u2 -r -- "Unexpected hint: $hint"; return 1; }
}

check_hint 'default machine'
check_hint "-guest's phone" -l "Mac's library"
check_hint 'lab $HOME [1]' --library-root "$work/test machines"
print 'Detached launch handoff, concurrent refusal, and timeout stop hints passed'
