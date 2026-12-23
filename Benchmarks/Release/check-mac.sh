#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
umask 077
root=$(mktemp -d /tmp/luma90.XXXXXX)
trap 'rm -rf "$root"' EXIT
isolated() {
    local base=$1
    shift
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$base" CFFIXED_USER_HOME="$base" TMPDIR="$base" \
        VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 nice -n 17 "$@"
}
entry=Scale
flags=(-j2 -swift-version 5)
if [ "${1:-}" = --metadata ] || [ "${1:-}" = --semantic ]; then
    if [ "$1" = --semantic ]; then entry=HotSemantic; else entry=Metadata; fi
    shift
    flags+=(-target arm64-apple-macosx14.0 -O -whole-module-optimization -num-threads 2)
fi
isolated "$root" swiftc "${flags[@]}" $(find Sources -name '*.swift' ! -name main.swift) \
    "Benchmarks/Release/$entry.swift" -o "$root/mac"
[ "$#" -gt 0 ] || set -- 1000
for n in "$@"; do
    case "$n" in 1000|10000|300000|500000) ;; *) exit 2 ;; esac
    stage="$root/luma90.$n"
    if [ "$entry" = HotSemantic ]; then
        for mode in shared local; do
            mkdir "$stage.$mode"
            isolated "$stage.$mode" "$root/mac" "$stage.$mode" "$n" "$mode"
            rm -rf "$stage.$mode"
        done
        continue
    fi
    mkdir "$stage"
    if [ "$entry" = Metadata ]; then
        isolated "$stage" "$root/mac" "$stage" "$n"
    else
        isolated "$stage" "$root/mac" "$stage" "$n" "${LUMA_SCALE_MODE:-}"
    fi
done
