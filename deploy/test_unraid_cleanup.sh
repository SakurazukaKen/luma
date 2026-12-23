#!/bin/bash
# Exercise a nested stage failure without Docker, elevated access or real pool mounts.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# = 0 ]]; then
    dir=$(mktemp -d /tmp/luma-cleanup.XXXXXXXX)
    trap 'find "$dir" -xdev -depth -delete' EXIT
    mkdir "$dir/ssd" "$dir/hdd"
    touch "$dir/ssd/keep" "$dir/hdd/keep"
    rc=0
    bash ./test_unraid_cleanup.sh "$dir" || rc=$?
    [[ $rc = 73 && -f "$dir/removed" && -f "$dir/ssd/keep" && -f "$dir/hdd/keep" ]] || exit 1
    [[ -z "$(find "$dir" -name '.luma91.*' -print)" ]] || exit 1
    echo "PASS: failed stage cleaned both owned paths and test tag"
    exit
fi
dir=$1
[[ "$dir" = /tmp/luma-cleanup.???????? && -d "$dir" && ! -L "$dir" ]] || exit 1
source ./unraid_scratch.sh
check_space() { :; }
engine() {
    case "$*" in
        "image inspect fixture --format {{.Id}}") echo synthetic ;;
        "image rm --no-prune fixture") touch "$dir/removed" ;;
        "run test") return 73 ;;
        *) return 1 ;;
    esac
}
name=fixture
reserve "$dir/ssd" "$dir/hdd"
image=synthetic
touch "$ssd/data" "$hdd/backup"
set -- other arguments
stage() { engine run "$@"; }
stage test
