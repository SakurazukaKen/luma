#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../../.."
work=$(mktemp -d /private/tmp/luma-people.XXXXXXXX)
media=$(mktemp -d)
trap 'rm -rf "$work" "$media"' EXIT
export LUMA_PEOPLE_MEDIA="$media"
mkdir "$work/home" "$work/tmp"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}"
export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-$work/cache}"
unset LUMA_SAM3D_HOME LUMA_RTMPOSE_HOME
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
sh Tests/build-isolated.sh "$work/check" -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 -whole-module-optimization -Onone \
    "${sources[@]}" Tests/Luma2/People/*.swift
"$work/check"
