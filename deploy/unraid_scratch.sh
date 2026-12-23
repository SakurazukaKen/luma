# Private temporary paths for test_unraid.sh and its failure regression.
file_id() {
    if [[ "$OSTYPE" = darwin* ]]; then
        stat -f '%d:%i' "$1"
    else
        stat -c '%d:%i' "$1"
    fi
}
discard() {
    [[ -n "$1" ]] || return 0
    [[ "$1" = "$2"/.luma91.???????????? && ! -L "$1" &&
       "$(file_id "$1")" = "$3" ]] || return 1
    find "$1" -xdev -depth -delete
}
cleanup() {
    result=$?
    trap - EXIT
    if [[ -n "$image" ]]; then
        if [[ "$(engine image inspect "$name" --format '{{.Id}}')" = "$image" ]]; then
            engine image rm --no-prune "$name" >/dev/null || result=1
        else
            result=1
        fi
    fi
    discard "$ssd" "$ssd_parent" "${ssd_id:-}" || result=1
    discard "$hdd" "$hdd_parent" "${hdd_id:-}" || result=1
    check_space 2621440
    echo "drill exit $result"
    exit "$result"
}

reserve() {
    # An EXIT trap can execute within a failing stage with different positional parameters.
    readonly ssd_parent=$1 hdd_parent=$2
    ssd= hdd= image=
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    ssd=$(mktemp -d "$ssd_parent/.luma91.XXXXXXXXXXXX")
    ssd_id=$(file_id "$ssd")
    hdd=$(mktemp -d "$hdd_parent/.luma91.XXXXXXXXXXXX")
    hdd_id=$(file_id "$hdd")
}
