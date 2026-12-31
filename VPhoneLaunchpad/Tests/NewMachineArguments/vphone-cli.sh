#!/bin/sh
# Stands in for `vphone-cli` in NewMachineArgumentsTests.sh: notes each call in
# the library it is for, and answers just enough for the next step to follow.
store=${0%/*/VPhone.bundle/*}
version=${0#"$store"/}
version=${version%%/*}
library=
previous=
line=$version
for argument in "$@"; do
    [ "$previous" = --library-root ] && library=$argument
    previous=$argument
    case $argument in
        "" | *[[:space:]]*) line="$line '$argument'" ;;
        *) line="$line $argument" ;;
    esac
done
case "$1 $2 $3" in
    "vm list "*) cat "$library/list.json" 2>/dev/null || echo "[]"; exit ;;
    "vm template list") cat "$store/templates.json"; exit ;;
    "vm launch --help")
        [ -e "$store/$version-help-fail" ] && exit 1
        if [ ! -e "$store/$version-no-feature" ]; then
            echo "  --enable-feature <feature>"
            echo "  --ramdisk"
        fi
        exit
        ;;
    "vm info "* | "recovery-probe "* | "host "*) exit ;;
esac
[ -d "$library" ] || exit 1
echo "$line" >> "$library/calls"
[ -e "$library/$3/refuse" ] && exit 1
case "$1 $2 $3" in
    "vm new "*) mkdir -p "$library/$3" ;;
    "vm create "*) mkdir -p "$library/$3" ;;
    "vm template find") cat "$library/find.json" ;;
    "vm template adopt") cat "$store/template.json" ;;
    "restore "*) touch "$library/$2/restored" ;;
    "vm launch "*)
        case " $* " in
            *" --dfu "*)
                echo "ECID=0x1234" > "$library/$3/udid-prediction.txt"
                waited=0
                while [ ! -e "$library/$3/restored" ] && [ $waited -lt 300 ]; do
                    sleep 0.2
                    waited=$((waited + 1))
                done
                ;;
            *) while [ -e "$library/$3/stays" ]; do sleep 0.1; done ;;
        esac
        ;;
esac
exit 0
