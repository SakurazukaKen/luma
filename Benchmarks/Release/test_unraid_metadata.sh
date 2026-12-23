#!/bin/bash
# Exercise interruption of a running tier without any pool, Docker or elevated privileges.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# = 0 ]]; then
    if bash unraid_metadata.sh pilot /tmp; then exit 1; fi
    if bash unraid_metadata.sh all /tmp; then exit 1; fi
    if bash unraid_metadata.sh 500000; then exit 1; fi
    root=$(mktemp -d /tmp/luma90-test.XXXXXXXX)
    trap 'find "$root" -xdev -depth -delete' EXIT
    mkdir "$root/ssd"
    touch "$root/ssd/keep"
    for fail in none build 1000 300000; do
        status=0
        bash test_unraid_metadata.sh "$root" all "$fail" || status=$?
        case "$fail" in
            none) [[ $status = 0 && "$(<"$root/events")" = "build 1000 10000 300000 500000" ]] || exit 1 ;;
            build) [[ $status = 73 && "$(<"$root/events")" = "build" ]] || exit 1 ;;
            1000) [[ $status = 73 && "$(<"$root/events")" = "build 1000" ]] || exit 1 ;;
            300000) [[ $status = 73 && "$(<"$root/events")" = "build 1000 10000 300000" ]] || exit 1 ;;
        esac
        [[ -f "$root/ssd/keep" && -z "$(find "$root/ssd" -name '.luma90.*' -print)" ]] || exit 1
    done
    echo "PASS: one build, sequential tiers, stop after any failed tier"
    status=0
    bash test_unraid_metadata.sh "$root" failure || status=$?
    [[ $status = 73 && -f "$root/ssd/keep" && -f "$root/image" && -f "$root/container" ]] || exit 1
    [[ -z "$(find "$root/ssd" -name '.luma90.*' -print)" ]] || exit 1
    echo "PASS: failed tier removed only its own container, image tag and scratch"
    status=0
    bash test_unraid_metadata.sh "$root" replaced || status=$?
    [[ $status = 1 && -f "$root/original/data" && -n "$(find "$root/ssd" -name replacement -print)" ]] || exit 1
    echo "PASS: retained both the moved and replacement directory"
    exit
fi
root=$1
[[ "$root" = /tmp/luma90-test.???????? && -d "$root" && ! -L "$root" ]] || exit 1
source ./unraid_metadata.sh
parent="$root/ssd"
name=luma90-synthetic
cid=$(printf 'c%.0s' {1..64})
image=sha256:$(printf 'a%.0s' {1..64})
engine() {
    case "$*" in
        "info "*) echo "$root/ssd" ;;
        "image inspect postgres:15-alpine "*) echo "$image" ;;
        "build "*)
            printf 'build' >> "$root/events"
            if [[ "$fail" = build ]]; then return 73; fi
            echo "$image" > "$scratch/image.id" ;;
        "run --pull=never "*)
            printf ' %s' "${!#}" >> "$root/events"
            if [[ "${!#}" = "$fail" ]]; then return 73; fi ;;
        "container ls -aq --no-trunc --filter label=luma.benchmark=$name") echo "$cid" ;;
        "container rm -f $cid") touch "$root/container" ;;
        "image inspect $name --format {{.Id}}") echo "$image" ;;
        "image rm --no-prune $name") touch "$root/image" ;;
        "run failure") return 73 ;;
        *) echo "Unexpected Docker command: $*" >&2; return 1 ;;
    esac
}
if [[ "$2" = all ]]; then
    fail=$3
    : > "$root/events"
    reserve_on_unraid() { reserve; cd ../..; }
    check_resources() { owned || exit 1; }
    install() {
        # Test scratch belongs to this user. Never chown to the container UID.
        if [[ "$1" = -d && "$2" = -o ]]; then mkdir "$scratch/tmp"; else command install "$@"; fi
    }
    main all
    exit
fi
reserve
echo "$cid" > "$scratch/container.id"
echo "$image" > "$scratch/image.id"
touch "$scratch/data"
if [[ "$2" = replaced ]]; then
    mv "$scratch" "$root/original"
    mkdir "$scratch"
    touch "$scratch/replacement"
    exit 0
fi
stage() { engine run "$@"; }
stage failure
