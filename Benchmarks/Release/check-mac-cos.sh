#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
umask 077
[ "$#" -gt 0 ] || set -- 1000
for n in "$@"; do
    case "$n" in 1000|10000|300000|500000) ;; *) exit 2 ;; esac
done
root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)luma90-cos.XXXXXX")
trap 'find "$root" -depth -delete' EXIT
isolated() {
    local base=$1
    shift
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$base" CFFIXED_USER_HOME="$base" TMPDIR="$base" \
        VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 nice -n 19 "$@"
}
isolated "$root" swiftc -j1 -swift-version 5 -target arm64-apple-macosx14.0 \
    -O -whole-module-optimization -num-threads 1 $(find Sources -name '*.swift' ! -name main.swift) \
    Benchmarks/Release/MacCos.swift -o "$root/mac"
for n in "$@"; do
    stage="$root/mac-cos-$n"
    mkdir "$stage"
    isolated "$stage" "$root/mac" "$stage" "$n"
    find "$stage" -depth -delete
done
